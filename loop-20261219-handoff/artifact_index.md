# 产物索引（2026-12-20 Loop 定稿）

- 定稿标识：`AIOMCP-20261220-08f2855` ／ `secretcli-20261220-fe57433`
- 覆盖范围：本轮从「决策 → 锁定 → 规格 v1/v2/R1 → 规格终审 → 四份修复 bundle → 最终复核/验收 → 巡检 → 本交接目录」的全部产物
- 共 **34 件在位输入产物**（另有 **2 件缺失**，单列于 §8）
- 全部 sha256 由本席在本机重算（`sha256sum`），非引用各目录自带的 `SHA256SUMS`；字节数由 `stat -c%s` 实测
- 路径均为绝对路径；跨 Agent 目录只读，未做任何写入

---

## 1. 阶段 S0 · 决策

| 产物 | 绝对路径 | 字节 | sha256 |
|---|---|---|---|
| `decisions.md` | `/trae/shared/agv2_16ce47d44ff41c7d92b16a67b639ad9d7754fd1c/loop-20261219-coordination/decisions.md` | 1,256 | `1f2a627eea32bc422b0d6d8d255702290636114def9512c8fac418b3e76dadcb` |

## 2. 阶段 S1 · 基线锁定

| 产物 | 绝对路径 | 字节 | sha256 |
|---|---|---|---|
| `lock_report.md` | `/trae/shared/agv2_ba05023ed421617620e615347ea7b18e4e14283c/loop-20261219-lock/lock_report.md` | 15,993 | `ad8df988577e7297acd3a6b95313687d658a06ca18c2dbd86d8142856f96f3a4` |
| `hashes.txt` | `/trae/shared/agv2_ba05023ed421617620e615347ea7b18e4e14283c/loop-20261219-lock/hashes.txt` | 5,092 | `cc359b2096863d7fe55a5ccdd19f052bad0578a0f99716e8907cc92f7e2a46e2` |
| `bundle-verify.log` | `/trae/shared/agv2_ba05023ed421617620e615347ea7b18e4e14283c/loop-20261219-lock/bundle-verify.log` | 3,053 | `373fe31d6928d4a6f707943e0924084ead7713bc3a49c8c2606f7fd638279dc7` |

## 3. 阶段 S2 · 缺陷规格（v1 / v2 / R1）

| 产物 | 绝对路径 | 字节 | sha256 |
|---|---|---|---|
| `defect_spec.md`（v1） | `/trae/shared/agv2_58d7f4c13c35f42dd3be477648d260c449d3ab2c/loop-20261219-spec/defect_spec.md` | 31,279 | `9701a6abd862d780175b9aae4fb9ebd20b714738f5e6f4b360767d0f40f2d9dd` |
| `defect_spec_v2.md`（v2） | `/trae/shared/agv2_58d7f4c13c35f42dd3be477648d260c449d3ab2c/loop-20261219-spec-v2/defect_spec_v2.md` | 42,165 | `3e641d6101e0953afe1cacedffbd7889021b363c4490b28ace119462e74e9d6b` |
| `substitution_note.md` | `/trae/shared/agv2_58d7f4c13c35f42dd3be477648d260c449d3ab2c/loop-20261219-spec-v2/substitution_note.md` | 3,905 | `37bc2d859fb0d844a412213393bfaf4866f5a9339d95539c388ad1df812d7e16` |
| `defect_spec_v2_r1.md`（R1 定稿） | `/trae/shared/agv2_58d7f4c13c35f42dd3be477648d260c449d3ab2c/loop-20261219-spec-v2-r1/defect_spec_v2_r1.md` | 49,388 | `cc30371ac9c416ae4e40e54f32267403dfb87fd550f80e213b0ecda3ee9040ec` |
| `spec_v2_r1_addendum.md` | `/trae/shared/agv2_58d7f4c13c35f42dd3be477648d260c449d3ab2c/loop-20261219-spec-v2-r1/spec_v2_r1_addendum.md` | 12,736 | `b45d9e897136d0c6bc5d659fe495c329bda8763663812cff07f90007931cf8d6` |

## 4. 阶段 S3 · 规格终审与验收 01

| 产物 | 绝对路径 | 字节 | sha256 |
|---|---|---|---|
| `spec_review.md`（终审 v1） | `/trae/shared/agv2_a040becc38a96342396ab1edd9d114a1adfbd6a3/loop-20261219-spec-review/spec_review.md` | 32,908 | `958cc55bfdfd853593233329299728745f1ce1eee4d867d3f079b718545c4d81` |
| `spec_review_v2.md`（终审 v2） | `/trae/shared/agv2_a040becc38a96342396ab1edd9d114a1adfbd6a3/loop-20261219-spec-review-v2/spec_review_v2.md` | 26,533 | `7c94730c870f17f46676f88dddce740c5aebdfe1dbe6740ad63bd12077a1b050` |
| `acceptance_01.md` | `/trae/shared/agv2_a040becc38a96342396ab1edd9d114a1adfbd6a3/loop-20261219-spec-review-v2/acceptance_01.md` | 8,827 | `eb36d0cb6bce456fd01679a02f2e90ae33acbdd51f1f613baa0f9b63066737a0` |

## 5. 阶段 S4 · 修复 bundle（四条线）

### 5.1 MCP 后端（`cc112be` → `a517d46`，过程线）

| 产物 | 绝对路径 | 字节 | sha256 |
|---|---|---|---|
| `mcp-backend-fix.bundle` | `/trae/shared/agv2_ba17578be0b5ee8261c5d1bd346110a7832c5f1e/loop-20261219-fix-mcp/mcp-backend-fix.bundle` | 31,043,767 | `49a9ab25fa66329179d9bb4d6aa77eeec4fb66bc3d20f7bc63ad6a3b9fe419bf` |
| `test.log` | `/trae/shared/agv2_ba17578be0b5ee8261c5d1bd346110a7832c5f1e/loop-20261219-fix-mcp/test.log` | 12,182 | `adb305e9af8736347135f51d89743fe3b8341e4b5d6e410d8c0b53ad8762a61c` |
| `diffstat.txt` | `/trae/shared/agv2_ba17578be0b5ee8261c5d1bd346110a7832c5f1e/loop-20261219-fix-mcp/diffstat.txt` | 610 | `c55d5f092c49ca583c14d6af1335b53a49467c992182798a99fdc6812b81a583` |

### 5.2 协议传输（`cc112be` → `9bc8219`，**superseded 过程证据**）

| 产物 | 绝对路径 | 字节 | sha256 |
|---|---|---|---|
| `transport-fix.bundle` | `/trae/shared/agv2_41e07c93d49cb636693651a45bb46e0fc9ab8846/loop-20261219-fix-transport/transport-fix.bundle` | 31,058,546 | `e2a68accd3f27a7e268873bfd5f753a5232e959d409242b120546f09f1a0ead9` |
| `test.log` | `/trae/shared/agv2_41e07c93d49cb636693651a45bb46e0fc9ab8846/loop-20261219-fix-transport/test.log` | 14,454 | `1d6239e380fd95433a8a792bed9dea31ea74a898ca8f59318475c4271a23c44c` |
| `diffstat.txt` | `/trae/shared/agv2_41e07c93d49cb636693651a45bb46e0fc9ab8846/loop-20261219-fix-transport/diffstat.txt` | 884 | `dce9111457514dc3c7dc651afec7a87bc51c2f4e6d0b3f4b39e157b5ed2336ba` |

### 5.3 集成（`cc112be` → `08f2855`，**唯一交付线**）

| 产物 | 绝对路径 | 字节 | sha256 |
|---|---|---|---|
| `aiomcp-integration.bundle` | `/trae/shared/agv2_7f023be59ae75c39f20b42d858306ac37d602970/loop-20261219-integration-aiomcp/aiomcp-integration.bundle` | 31,051,945 | `c729a5d9314738749f95fb9ffeb74ff15a6eceb66eee1b1a59d14378f2c14dad` |
| `test.log` | `/trae/shared/agv2_7f023be59ae75c39f20b42d858306ac37d602970/loop-20261219-integration-aiomcp/test.log` | 10,238 | `348e8d1c9429a605e91732aa1297ccc4d080be5dc5971eda1862b379ecb48f3f` |
| `commit_list.txt` | `/trae/shared/agv2_7f023be59ae75c39f20b42d858306ac37d602970/loop-20261219-integration-aiomcp/commit_list.txt` | 968 | `d6430af1a10cba7c1358d837bab37736d1ffa87ba12e5e715191b9912d792ff8` |

### 5.4 secretcli 主修复（`d7fbf9c` → `41e8783`）

| 产物 | 绝对路径 | 字节 | sha256 |
|---|---|---|---|
| `secretcli-fix.bundle` | `/trae/shared/agv2_1e1b803160daab335d3ebf8627616c2b2daff05a/loop-20261219-fix-secretcli/secretcli-fix.bundle` | 177,376 | `b8314c2ac183c73a7cf5d828f03546c49244f790af2aab0b919bd7b7d4000fed` |
| `test.log` | `/trae/shared/agv2_1e1b803160daab335d3ebf8627616c2b2daff05a/loop-20261219-fix-secretcli/test.log` | 12,747 | `c7feb5124808dee90b7a350ce31d776975414c00cca029cd1f48e1a89d740097` |
| `diffstat.txt` | `/trae/shared/agv2_1e1b803160daab335d3ebf8627616c2b2daff05a/loop-20261219-fix-secretcli/diffstat.txt` | 1,164 | `1dc29a8abcb1162ecd818bcdf284b9e956353410d218aa9ba6dff173f85dd0d1` |
| `patches/0001-fix-secretcli-purge-S-3-S-4-S-6-S-7.patch` | `/trae/shared/agv2_1e1b803160daab335d3ebf8627616c2b2daff05a/loop-20261219-fix-secretcli/patches/0001-fix-secretcli-purge-S-3-S-4-S-6-S-7.patch` | 50,791 | `13b5efc7c9dd49caecb64e87d4114ed966da900f1d5684c6907f3385bf4ad7c2` |

### 5.5 secretcli R2（`41e8783` → `fe57433`，**定稿 HEAD**）

| 产物 | 绝对路径 | 字节 | sha256 |
|---|---|---|---|
| `secretcli-fix-r2.bundle` | `/trae/shared/agv2_1e1b803160daab335d3ebf8627616c2b2daff05a/loop-20261219-fix-secretcli-r2/secretcli-fix-r2.bundle` | 179,565 | `83e9e82727ba217f5768d51a5a994d3be35f391b097a8757c4d14c22c821b612` |
| `test.log` | `/trae/shared/agv2_1e1b803160daab335d3ebf8627616c2b2daff05a/loop-20261219-fix-secretcli-r2/test.log` | 3,879 | `225172c93a560a9b2ea3606121f48c0b78907237ee610af3313454d67d7e73c8` |
| `diffstat.txt` | `/trae/shared/agv2_1e1b803160daab335d3ebf8627616c2b2daff05a/loop-20261219-fix-secretcli-r2/diffstat.txt` | 261 | `1e6aa72ddbe70b192447fa80de9cb738014a2aa4216549d7db35b3854c08cb8d` |
| `patches/0001-fix-secretcli-selftest-11-R2.patch` | `/trae/shared/agv2_1e1b803160daab335d3ebf8627616c2b2daff05a/loop-20261219-fix-secretcli-r2/patches/0001-fix-secretcli-selftest-11-R2.patch` | 7,810 | `ceb0a7e73cb5c265371058840ef4befe24aa9b64d331945fbcf3d63614f98384` |

## 6. 阶段 S5 · 最终复核与验收 02

| 产物 | 绝对路径 | 字节 | sha256 |
|---|---|---|---|
| `final_review.md` | `/trae/shared/agv2_a040becc38a96342396ab1edd9d114a1adfbd6a3/loop-20261219-final-review/final_review.md` | 16,179 | `88e05dc74c90efecc764497c29a0074d8817a1d7ba5f6da005c83173e2a6bf0c` |
| `acceptance_02.md` | `/trae/shared/agv2_a040becc38a96342396ab1edd9d114a1adfbd6a3/loop-20261219-final-review/acceptance_02.md` | 7,817 | `8a39367bae31597e30c328fcfa9ca5f8aecad8c72f1ba2cacc1476db73a91c92` |
| `final_review_evidence.log` | `/trae/shared/agv2_a040becc38a96342396ab1edd9d114a1adfbd6a3/loop-20261219-final-review/final_review_evidence.log` | 21,703 | `23b29cfb83c172a52e748cc665897f6b7c9020665309691d1f1e2ac3c662eb43` |

## 7. 阶段 S6 · 巡检

| 产物 | 绝对路径 | 字节 | sha256 |
|---|---|---|---|
| `patrol_01.md` | `/trae/shared/agv2_deec1c6d672776d8f46595f74bdbdc4ef1985707/loop-20261219-patrol/patrol_01.md` | 10,251 | `885534404d3e9c09d9e9835a0e69fbf0992f648d7db50f13adfdd3e1a261edff` |
| `patrol_02.md` | `/trae/shared/agv2_deec1c6d672776d8f46595f74bdbdc4ef1985707/loop-20261219-patrol/patrol_02.md` | 24,630 | `02f32aa8df4b11e8138b3856051e3603a4b920c6d7bcd42119c251458a5ad9a6` |

## 8. 缺失产物（2 件，已在 `unresolved.md` E-1/E-2 登记）

| 期望产物 | 期望路径 | 实测 | 影响 |
|---|---|---|---|
| `final_review_r2.md`（R1/R2 复核） | `/trae/shared/agv2_a040becc38a96342396ab1edd9d114a1adfbd6a3/loop-20261219-final-review-r2/final_review_r2.md` | **不存在**（该 Agent 下无 `loop-20261219-final-review-r2/` 目录；全盘 `find` 0 命中） | R1/R2 独立签认缺失；R1 由 addendum 自证、R2 由本席复跑支撑 |
| `acceptance_03.md`（第三段验收） | 父任务约定「各自 review 目录下」 | **不存在**（全盘 `find` 0 命中；现有仅 01、02） | `acceptance_02.md` 自述「有新提交即失效」，R2 的 `fe57433` 已使其过期 |

## 9. 本目录产物（交接交付物）

| 产物 | 字节 | sha256 |
|---|---|---|
| `final_handoff.md` | 13,770 | `1bdb13741c821b4cf62dcb449a47d9d0fcaa9110cd22000e358400b68a9fff5d` |
| `verdict_ledger.md` | 16,724 | `afe0570a80fca2e6a2b0601e94b29b8a953dbdc40f5c41da1b9d6e17b3cd4956` |
| `unresolved.md` | 12,246 | `cb56d0ee925002a05a2d290a07f90e6cf799988b8fa0a9badb51c9bffdce0425` |
| `artifact_index.md` | 本文件 | 见 `SHA256SUMS`（自指哈希不可内嵌） |
| `SHA256SUMS` | 见文件 | 覆盖上述 4 份文档，`sha256sum -c` 期望 **4/4 OK** |

> 校验命令：

```bash
cd /trae/shared/agv2_206064b9b47be927586641e6665fbaf1b19cb004/loop-20261219-handoff
sha256sum -c SHA256SUMS
```

## 10. 计数自校验

| 阶段 | 件数 |
|---|---|
| S0 决策 | 1 |
| S1 锁定 | 3 |
| S2 规格 | 5 |
| S3 规格终审/验收 01 | 3 |
| S4 修复 bundle | 17 |
| S5 最终复核/验收 02 | 3 |
| S6 巡检 | 2 |
| **在位合计** | **34** |
| 缺失 | 2（`final_review_r2.md`、`acceptance_03.md`） |
| 本目录交接文档 | 4 + `SHA256SUMS` |

> 说明：五份 bundle 合计 **93,511,199 B（≈93.5 MB / 89.2 MiB）**（31,043,767 + 31,058,546 + 31,051,945 + 177,376 + 179,565），均只做读取哈希，未复制进本目录；交接时按 §5 的绝对路径取件。
