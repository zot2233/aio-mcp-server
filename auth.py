#!/usr/bin/env python3
"""凭据与授权：refs + records 分层，业务只拿引用，不缓存明文。

- records: 非敏感元数据（provider、过期时间、状态），存 JSON，可公开读。
- refs: 指向钥匙串条目的引用（keychain://service/account）或环境变量（env:NAME）。
- 每次解析都重新读钥匙串，替换凭据后下一次调用立即生效，无需重启。
- 不打印任何令牌值。
"""
import base64
import ctypes
import ctypes.util
import hashlib
import json
import os
import secrets
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.parse

HOME = os.path.expanduser("~")
STATE_DIR = os.path.join(HOME, ".config/aisandbox/aio-mcp")
RECORDS_PATH = os.path.join(STATE_DIR, "oauth_records.json")

KEYCHAIN_SERVICE = "aio-mcp"


class CredentialError(Exception):
    pass


_SEC = None
_CF = None


def _frameworks():
    """延迟加载 Security/CoreFoundation；失败时抛 CredentialError。"""
    global _SEC, _CF
    if _SEC is None:
        sec_path = ctypes.util.find_library("Security")
        cf_path = ctypes.util.find_library("CoreFoundation")
        if not sec_path or not cf_path:
            raise CredentialError("Security framework unavailable")
        sec = ctypes.CDLL(sec_path)
        cf = ctypes.CDLL(cf_path)
        c = ctypes
        sec.SecKeychainFindGenericPassword.argtypes = [
            c.c_void_p, c.c_uint32, c.c_char_p, c.c_uint32, c.c_char_p,
            c.POINTER(c.c_uint32), c.POINTER(c.c_void_p), c.POINTER(c.c_void_p)]
        sec.SecKeychainFindGenericPassword.restype = c.c_int32
        sec.SecKeychainAddGenericPassword.argtypes = [
            c.c_void_p, c.c_uint32, c.c_char_p, c.c_uint32, c.c_char_p,
            c.c_uint32, c.c_char_p, c.POINTER(c.c_void_p)]
        sec.SecKeychainAddGenericPassword.restype = c.c_int32
        sec.SecKeychainItemModifyAttributesAndData.argtypes = [
            c.c_void_p, c.c_void_p, c.c_uint32, c.c_char_p]
        sec.SecKeychainItemModifyAttributesAndData.restype = c.c_int32
        sec.SecKeychainItemFreeContent.argtypes = [c.c_void_p, c.c_void_p]
        sec.SecKeychainItemFreeContent.restype = c.c_int32
        cf.CFRelease.argtypes = [c.c_void_p]
        cf.CFRelease.restype = None
        _SEC, _CF = sec, cf
    return _SEC, _CF


def _keychain_set_native(service, account, value):
    """直接调用 Security.framework 写钥匙串：明文不进入 argv，ps 不可见。"""
    sec, cf = _frameworks()
    c = ctypes
    svc = service.encode("utf-8")
    acct = account.encode("utf-8")
    val = value.encode("utf-8")
    item = c.c_void_p()
    pw_len = c.c_uint32()
    pw_data = c.c_void_p()
    status = sec.SecKeychainFindGenericPassword(
        None, len(svc), svc, len(acct), acct,
        c.byref(pw_len), c.byref(pw_data), c.byref(item))
    if status == 0:
        try:
            rc = sec.SecKeychainItemModifyAttributesAndData(
                item, None, len(val), val)
        finally:
            if pw_data:
                sec.SecKeychainItemFreeContent(None, pw_data)
            if item:
                cf.CFRelease(item)
        if rc != 0:
            raise CredentialError(f"keychain update failed ({rc})")
        return
    if status == -25300:  # errSecItemNotFound
        rc = sec.SecKeychainAddGenericPassword(
            None, len(svc), svc, len(acct), acct, len(val), val, None)
        if rc != 0:
            raise CredentialError(f"keychain write failed ({rc})")
        return
    raise CredentialError(f"keychain lookup failed ({status})")


class CredentialStore:
    """refs -> 明文，只在调用点短暂存在；不做任何跨调用缓存。"""

    def __init__(self, service=KEYCHAIN_SERVICE):
        self.service = service

    # ---------- refs ----------
    @staticmethod
    def parse_ref(ref):
        if not ref:
            return None
        if ref.startswith("keychain://"):
            rest = ref[len("keychain://"):]
            svc, _, acct = rest.partition("/")
            return ("keychain", svc, acct)
        if ref.startswith("env:"):
            return ("env", ref[4:], "")
        return None

    def resolve(self, ref):
        parsed = self.parse_ref(ref)
        if not parsed:
            raise CredentialError("invalid credential ref")
        kind, a, b = parsed
        if kind == "env":
            v = os.environ.get(a)
            if not v:
                raise CredentialError(f"env {a} not set")
            return v
        return self.keychain_get(a, b)

    # ---------- keychain ----------
    def keychain_get(self, service, account):
        try:
            # 2026-12-23 F-06：按字节读取，避免 text=True 的 universal newlines 改写 CR/CRLF；
            # security -w 只追加一个协议 LF，只剥恰好一个，保留值自身的 CR/CRLF。
            cp = subprocess.run(
                ["security", "find-generic-password", "-a", account, "-s", service, "-w"],
                capture_output=True, timeout=10)
        except Exception as e:
            raise CredentialError(f"keychain read failed: {type(e).__name__}")
        if cp.returncode != 0:
            raise CredentialError("keychain item not found")
        v = cp.stdout
        if v.endswith(b"\n"):
            v = v[:-1]
        try:
            return v.decode("utf-8")
        except UnicodeDecodeError:
            raise CredentialError("keychain read failed: UnicodeDecodeError")

    def keychain_set(self, service, account, value):
        # 明文只走 Security.framework，绝不作为 argv 传给 security CLI。
        _keychain_set_native(service, account, value)

    def keychain_delete(self, service, account):
        subprocess.run(
            ["security", "delete-generic-password", "-a", account, "-s", service],
            capture_output=True, text=True, timeout=10)

    def ref_for(self, account, service=None):
        return f"keychain://{service or self.service}/{account}"


class OAuthRecordStore:
    """非敏感授权记录；原子写，权限 600。"""

    def __init__(self, path=RECORDS_PATH):
        self.path = path
        self.lock = threading.Lock()
        os.makedirs(os.path.dirname(path), exist_ok=True)

    def all(self):
        with self.lock:
            return self._read()

    def get(self, provider):
        return self.all().get(provider)

    def upsert(self, provider, record):
        with self.lock:
            data = self._read(for_write=True)
            data[provider] = record
            self._write(data)
            return record

    def remove(self, provider):
        with self.lock:
            data = self._read(for_write=True)
            data.pop(provider, None)
            self._write(data)

    def _read(self, for_write=False):
        try:
            with open(self.path, encoding="utf-8") as f:
                return json.load(f) or {}
        except FileNotFoundError:
            return {}
        except Exception as e:
            # 状态读取保留旧的空快照行为；写入绝不能把损坏/不可读的旧库覆盖掉。
            if for_write:
                raise
            # 2026-12-13 审查 M8：损坏库不再静默当空库。把损坏文件隔离备份并
            # 记下信息，上层（auth_status）据此向 GUI 报 AUTH_STORE_CORRUPT，
            # 而不是让所有授权状态突然消失且无人知晓。
            self.corrupt_info = self._quarantine(e)
            return {}

    def _quarantine(self, exc):
        # 2026-12-13 复审 R2：两个线程同时撞上损坏文件时，后到的会把 backup
        # 覆盖成 None。已置位就直接复用首次的隔离信息。
        existing = getattr(self, "corrupt_info", None)
        if existing:
            return existing
        ts = time.strftime("%Y%m%d-%H%M%S")
        dst = f"{self.path}.corrupt-{ts}"
        try:
            os.replace(self.path, dst)
        except Exception:
            dst = None
        info = {"code": "AUTH_STORE_CORRUPT", "path": self.path,
                "backup": dst, "error": f"{type(exc).__name__}: {exc}"}
        try:
            sys.stderr.write(f"aio-mcp auth: auth store corrupt, backed up to "
                             f"{dst} ({type(exc).__name__})\n")
        except Exception:
            pass
        return info

    def _write(self, data):
        tmp = self.path + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(data, f, ensure_ascii=False, indent=2)
        os.chmod(tmp, 0o600)
        os.replace(tmp, self.path)
        # 2026-12-13 复审 R2：记录库已用新内容重写成功，损坏标记必须清掉。
        # 放在存储层：任何写成功（save_tokens/upsert/remove）都生效。
        if getattr(self, "corrupt_info", None):
            self.corrupt_info = None


def pkce_pair():
    verifier = base64.urlsafe_b64encode(secrets.token_bytes(48)).decode().rstrip("=")
    challenge = base64.urlsafe_b64encode(
        hashlib.sha256(verifier.encode()).digest()).decode().rstrip("=")
    return verifier, challenge


class OAuthManager:
    """OAuth 2.1 授权码 + PKCE，本地回环回调；refresh token 存钥匙串。

    状态：unauthorized / authorized / expiring / needs_reauth
    """

    def __init__(self, store=None, records=None):
        self.store = store or CredentialStore()
        self.records = records or OAuthRecordStore()
        self.pending = {}          # state -> pkce verifier
        self.pending_lock = threading.Lock()
        self.refresh_locks = {}
        self.refresh_locks_guard = threading.Lock()

    def _refresh_lock(self, provider):
        guard = getattr(self, "refresh_locks_guard", None)
        if guard is None:
            guard = threading.Lock()
            self.refresh_locks_guard = guard
        locks = getattr(self, "refresh_locks", None)
        if locks is None:
            locks = {}
            self.refresh_locks = locks
        with guard:
            return self.refresh_locks.setdefault(provider, threading.RLock())

    # ---------- 状态 ----------
    def status(self, provider):
        rec = self.records.get(provider)
        if not rec:
            return {"provider": provider, "state": "unauthorized",
                    "expires_at": None, "seconds_left": None,
                    "has_refresh_token": False}
        if rec.get("mode") == "static":
            # 2026-12-07：手工录入的长期令牌（如 GitHub PAT）。没有过期时间，
            # 不走刷新；status 永远 authorized，直到用户撤销或重新走 OAuth。
            return {"provider": provider, "state": "authorized",
                    "expires_at": None, "seconds_left": None,
                    "has_refresh_token": False, "mode": "static",
                    "scopes": rec.get("scopes") or [],
                    "last_save_error": rec.get("last_save_error"),
                    "last_save_error_at": rec.get("last_save_error_at")}
        exp = rec.get("expires_at")
        now = time.time()
        left = None if exp is None else int(exp - now)
        if rec.get("state") == "needs_reauth":
            st = "needs_reauth"
        elif exp is not None and left is not None and left <= 0 and not rec.get("refresh_ref"):
            st = "needs_reauth"
        elif exp is not None and left is not None and left <= 300:
            st = "expiring"
        else:
            st = "authorized"
        return {"provider": provider, "state": st, "expires_at": exp,
                "seconds_left": left,
                "has_refresh_token": bool(rec.get("refresh_ref")),
                "scopes": rec.get("scopes") or [],
                # 2026-12-13 复审 R5：令牌保存失败的标记要能被上层/GUI 看到。
                "last_save_error": rec.get("last_save_error"),
                "last_save_error_at": rec.get("last_save_error_at")}

    # ---------- 授权 ----------
    def begin(self, provider, cfg):
        """生成授权 URL；调用方负责打开浏览器，回调由 wait_callback 接收。"""
        verifier, challenge = pkce_pair()
        state = secrets.token_urlsafe(24)
        with self.pending_lock:
            # 2026-12-13 审查 M6：把 provider 一并记进 pending。finish 以它为准
            # 保存令牌，防止回调端口/路径复用错位时把令牌写到别的 provider 名下。
            self.pending[state] = {"verifier": verifier, "cfg": cfg,
                                   "provider": provider}
        redirect_uri = cfg["redirect_uri"]
        params = {
            "response_type": "code",
            "client_id": cfg["client_id"],
            "redirect_uri": redirect_uri,
            "state": state,
            "code_challenge": challenge,
            "code_challenge_method": "S256",
        }
        if cfg.get("scopes"):
            params["scope"] = " ".join(cfg["scopes"])
        url = cfg["authorize_url"] + ("&" if "?" in cfg["authorize_url"] else "?") \
            + urllib.parse.urlencode(params)
        return {"authorize_url": url, "state": state, "redirect_uri": redirect_uri}

    def finish(self, provider, code, state):
        with self.pending_lock:
            entry = self.pending.pop(state, None)
        if not entry:
            raise CredentialError("unknown or expired state")
        # 2026-12-13 审查 M6：以 pending 里登记的 provider 为准。不同 provider
        # 共用同一个回调端口/路径时，回调闭包里的 provider 可能对不上。
        owner = entry.get("provider") or provider
        cfg = entry["cfg"]
        data = urllib.parse.urlencode({
            "grant_type": "authorization_code",
            "code": code,
            "client_id": cfg["client_id"],
            "redirect_uri": cfg["redirect_uri"],
            "code_verifier": entry["verifier"],
        }).encode()
        started = time.time()
        tok = self._token_request(cfg["token_url"], data, cfg.get("client_secret_ref"))
        # 2026-12-13 复审 R5：换令牌是网络请求，不持锁（否则阻塞并发 refresh）；
        # 改为落库前比对记录时间戳——期间若有并发刷新写过更新的记录，
        # 本次「旧签发」直接丢弃，不再覆盖新令牌。
        with self._refresh_lock(owner):
            cur = self.records.get(owner) or {}
            if float(cur.get("updated_at") or 0) > started:
                return self.status(owner)
            self._save_tokens(owner, cfg, tok)
        return self.status(owner)

    def refresh(self, provider):
        # 与 access_token 共用同一把 provider 锁（RLock，可嵌套）。
        # 否则 admin/set_enabled 直接调用 refresh() 会与 access_token 的刷新并发，
        # 旧请求的失败结果可能把刚写入的新令牌覆盖回 needs_reauth。
        with self._refresh_lock(provider):
            rec = self.records.get(provider)
            if not rec or not rec.get("refresh_ref"):
                rec = dict(rec or {})
                rec["state"] = "needs_reauth"
                raise CredentialError("no refresh token; re-authorization required")
            refresh_token = self.store.resolve(rec["refresh_ref"])
            cfg = rec.get("cfg") or {}
            # 记录本次尝试时间：needs_reauth 的瞬时故障自动重试有 5 分钟冷却，
            # 避免上游每 3 秒重连就打一次 token 端点。
            rec["last_refresh_attempt_at"] = time.time()
            self.records.upsert(provider, rec)
            data = urllib.parse.urlencode({
                "grant_type": "refresh_token",
                "refresh_token": refresh_token,
                "client_id": cfg.get("client_id", ""),
            }).encode()
            try:
                tok = self._token_request(cfg["token_url"], data,
                                          cfg.get("client_secret_ref"))
            except CredentialError as e:
                # 只有 token 端点明确拒绝（HTTP 400/401，invalid_grant 等）才是真的需要重新授权；
                # URLError / 超时 / 5xx 属于瞬时网络或服务端故障，保留原记录与 refresh token，
                # 下次启动可自动重试。否则一次断网就把状态永久打成 needs_reauth。
                msg = str(e)
                permanent = ("HTTP 400" in msg or "HTTP 401" in msg
                             or "invalid_grant" in msg or "invalid_token" in msg)
                if permanent:
                    rec["state"] = "needs_reauth"
                    self.records.upsert(provider, rec)
                raise
            self._save_tokens(provider, cfg, tok)
            return self.status(provider)

    def access_token(self, provider):
        """每次调用重新解析；临近过期自动刷新。不返回给日志。"""
        with self._refresh_lock(provider):
            rec = self.records.get(provider)
            if rec and rec.get("mode") == "static":
                if not rec.get("access_ref"):
                    raise CredentialError("access token ref missing")
                return self.store.resolve(rec["access_ref"])
            st = self.status(provider)
            if st["state"] == "unauthorized":
                raise CredentialError("not authorized")
            refreshed = False
            if st["state"] == "needs_reauth":
                # 旧版本可能把一次瞬时网络错误误标成 needs_reauth。
                # 只要 refresh token 还在，每 5 分钟允许自动重试一次；
                # 真正被拒时 refresh() 会再次标记，不会无限重试。
                rec = self.records.get(provider) or {}
                last = float(rec.get("last_refresh_attempt_at") or 0)
                if rec.get("refresh_ref") and time.time() - last > 300:
                    self.refresh(provider)
                    st = self.status(provider)
                    refreshed = True
                else:
                    raise CredentialError("re-authorization required")
            # 同一次调用只刷新一次：刚换到的新令牌即使 expires_in <= 300
            # 也直接返回，避免 needs_reauth → expiring 连打两次 token 端点。
            if not refreshed and st["state"] == "expiring" and st.get("has_refresh_token"):
                self.refresh(provider)
                st = self.status(provider)
            rec = self.records.get(provider)
            if not rec or not rec.get("access_ref"):
                raise CredentialError("access token ref missing")
            return self.store.resolve(rec["access_ref"])

    def revoke(self, provider):
        rec = self.records.get(provider)
        if rec:
            for key in ("access_ref", "refresh_ref"):
                ref = rec.get(key)
                if not ref:
                    continue
                parsed = self.store.parse_ref(ref)
                if parsed and parsed[0] == "keychain":
                    self.store.keychain_delete(parsed[1], parsed[2])
        self.records.remove(provider)
        return self.status(provider)

    def set_static_token(self, provider, token, scopes=None):
        """手工录入长期令牌（如 GitHub PAT）：只存钥匙串，记录不带过期时间。

        之前 OAuth 流程留下的 refresh token 一并清掉，避免记录回退到 OAuth
        模式时拿旧 refresh 去自动刷新。用户在 GUI 重新走 OAuth 会覆盖本记录。
        """
        token = (token or "").strip()
        if not token:
            raise CredentialError("empty token")
        rec = self.records.get(provider) or {}
        account = f"{provider}-access"
        self.store.keychain_set(self.store.service, account, token)
        ref = rec.get("refresh_ref")
        parsed = self.store.parse_ref(ref) if ref else None
        if parsed and parsed[0] == "keychain":
            self.store.keychain_delete(parsed[1], parsed[2])
        self.records.upsert(provider, {
            "provider": provider,
            "mode": "static",
            "access_ref": self.store.ref_for(account),
            "refresh_ref": None,
            "expires_at": None,
            "scopes": list(scopes or rec.get("scopes") or []),
            "cfg": rec.get("cfg") or {},
            "updated_at": time.time(),
        })
        return self.status(provider)

    # ---------- 内部 ----------
    def _token_request(self, token_url, data, client_secret_ref=None):
        import urllib.request
        headers = {"Content-Type": "application/x-www-form-urlencoded",
                   "Accept": "application/json"}
        if client_secret_ref:
            secret = self.store.resolve(client_secret_ref)
            data += b"&" + urllib.parse.urlencode({"client_secret": secret}).encode()
        req = urllib.request.Request(token_url, data=data, headers=headers, method="POST")
        try:
            with urllib.request.urlopen(req, timeout=30) as resp:
                return json.loads(resp.read().decode())
        except urllib.error.HTTPError as e:
            body = ""
            try:
                body = e.read().decode(errors="replace")[:300]
            except Exception:
                pass
            # 带上 error code，refresh() 才能区分「令牌被拒」与「服务端临时错误」。
            code = ""
            try:
                code = (json.loads(body).get("error") or "")
            except Exception:
                pass
            raise CredentialError(f"token endpoint HTTP {e.code} {code}".strip())
        except Exception as e:
            raise CredentialError(f"token endpoint failed: {type(e).__name__}")

    def _save_tokens(self, provider, cfg, tok):
        # 2026-12-13 审查 M7：RLock 可重入，refresh/finish 已持锁时不会死锁。
        with self._refresh_lock(provider):
            self._save_tokens_locked(provider, cfg, tok)
        return self.status(provider)

    _UNREAD = object()

    def _safe_keychain_get(self, account):
        """读旧值；读失败返回哨兵，回滚时不得据此删除（R5）。

        2026-12-13 复审 R5：原实现把瞬时读失败当成「没有旧值」，
        回滚会执行 keychain_delete，把仍在用的旧令牌删掉。
        """
        try:
            return self.store.keychain_get(self.store.service, account)
        except Exception:
            return self._UNREAD

    def _restore_secret(self, account, old_value):
        if old_value is self._UNREAD:
            # 旧值读不到就什么都不做：宁可留下新值，也不能误删仍在用的旧值。
            return
        try:
            if old_value is None:
                self.store.keychain_delete(self.store.service, account)
            else:
                self.store.keychain_set(self.store.service, account, old_value)
        except Exception:
            pass

    def _save_tokens_locked(self, provider, cfg, tok):
        existing = self.records.get(provider) or {}
        if existing.get("mode") == "static":
            # 2026-12-07：已有手工录入的长期令牌（PAT）时，OAuth 完成不得覆盖它。
            # 实测 GUI 里再点一次「授权」就把 PAT 记录换成了 8 小时令牌，重启又要授权。
            # 要换回 OAuth 模式，先在 GUI 撤销（删除记录），再重新授权。
            return self.status(provider)
        now = time.time()
        expires_in = tok.get("expires_in")
        expires_at = now + float(expires_in) if expires_in else None
        access_account = f"{provider}-access"
        access_ref = self.store.ref_for(access_account)
        refresh_account = f"{provider}-refresh"
        refresh_ref = None
        has_new_refresh = bool(tok.get("refresh_token"))
        if has_new_refresh:
            refresh_ref = self.store.ref_for(refresh_account)
        else:
            refresh_ref = existing.get("refresh_ref")
        record = {
            "provider": provider,
            "access_ref": access_ref,
            "refresh_ref": refresh_ref,
            "expires_at": expires_at,
            "scopes": (cfg.get("scopes") or []),
            "cfg": {k: cfg.get(k) for k in
                    ("client_id", "client_secret_ref", "token_url",
                     "authorize_url", "redirect_uri")},
            "updated_at": now,
        }
        # 2026-12-13 审查 M7：钥匙串与记录要么全写成，要么回滚到旧值。
        # 原实现先写两个钥匙串再 upsert，任一步失败都会留下「记录指向旧值、
        # 钥匙串已是新值」或反过来的半套状态。
        old_access = self._safe_keychain_get(access_account)
        old_refresh = self._safe_keychain_get(refresh_account) if has_new_refresh else None
        wrote_access = False
        wrote_refresh = False
        try:
            self.store.keychain_set(self.store.service, access_account,
                                    tok["access_token"])
            wrote_access = True
            if has_new_refresh:
                self.store.keychain_set(self.store.service, refresh_account,
                                        tok["refresh_token"])
                wrote_refresh = True
            self.records.upsert(provider, record)
            # 2026-12-13 复审 R2：记录已重新写成功，损坏标记必须清掉。
            # 原实现永不清除，重新授权后 usable 仍为 false，set_enabled 反复重走 OAuth。
            try:
                if getattr(self.records, "corrupt_info", None):
                    self.records.corrupt_info = None
            except Exception:
                pass
        except Exception as e:
            if wrote_access:
                self._restore_secret(access_account, old_access)
            if wrote_refresh:
                self._restore_secret(refresh_account, old_refresh)
            # 2026-12-13 复审 R5：裁决要求「失败时保留旧记录并标记」。
            # 标记尽力而为：记录库本身写不进去时不阻断原异常。
            try:
                marker = dict(existing)
                marker["last_save_error"] = f"{type(e).__name__}: {e}"
                marker["last_save_error_at"] = time.time()
                self.records.upsert(provider, marker)
            except Exception:
                pass
            raise CredentialError(f"令牌保存失败：{type(e).__name__}: {e}")
