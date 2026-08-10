# TextureMesh 效率优化（候选视图截断 + 离群点检测并行化）

结论：两项针对 TextureMesh CPU 热点的优化，叠加后 `3m39s → 2m16s`（**1.61×**）：

1. **候选视图截断**（`--max-candidate-views`，默认 10）：视图选择推断（LBP）在高重叠采集下占 TextureMesh **73%** 耗时，成因是每面候选视图数进推断成本的平方项。截断到 10 后 `3m39s → 2m28s`（1.48×），选中视图质量不降反升。`8` 更快约 12s 但接缝增量翻倍，作为速度优先档留在 `reconstruction-fast.json`。
2. **`FaceOutlierDetection` 并行化**：该阶段原本串行，占 TextureMesh 9%。加 OpenMP 后 `13.49s → 1.05s`（**12.8×**，12 线程近线性），无参数、无质量代价。

两项都不改变纹理图数量（仍为 2 张 8192×8192）。

测试条件：同一份 `scene_mesh.ply`（1,703,470 顶点 / 3,406,279 面）、41 张图、`max_threads=12`、CUDA device 0、packing heuristic 100、seam leveling 全关。各变体只差 `--max-candidate-views`，其余选项逐字相同。

---

## 一、瓶颈分布（验证）

用未修改的 Release 二进制加 `--verbosity 4` 即可打开 `DEBUG_ULTIMATE`，直接读到 LBP 每轮耗时：

```
15:36:40 [App]  53. e: 843256  d: 784.375   t: 1s584ms
...
15:37:54 [App] 100. e: 825166  d: 149.062   t: 1s563ms
15:37:54 [App] Inference aborted (energy increased): 101 iterations, 825017 energy (2m40s307ms)
15:38:06 [App] Mesh texturing completed: 3m40s917ms
```

| 项目 | 耗时 | 占 TextureMesh |
|------|-----:|---------------:|
| LBP inference（101 轮 × ~1.55s） | 160.3s | **73%** |
| `FaceViewSelection` 其余部分 | 54.9s | 25% |
| &nbsp;&nbsp;其中 `FaceOutlierDetection`（串行） | 13.5s | 6% |
| atlas 生成 + packing | 5.1s | 2% |
| **合计** | **220.9s** | 100% |

`FaceOutlierDetection` 的 13.5s 是后续单独加计时器测出的（见第三节），它嵌在 `ListCameraFaces` 内部，原始日志只报 `FaceViewSelection` 的合计耗时。

新增的统计行印证了成因：

```
Candidate views: 13.34 mean (33 max) -> 13.34 mean kept; 0/3406279 faces truncated to 0 views
```

平均每面 **13.34** 个候选视图、最多 **33** 个。LBP 内层是 `|labels1| × |labels2| × |incomingEdges|`（[LBP.h:135-155](../3rd/openMVS-2.4.0/libs/Math/LBP.h#L135)），标签数进平方项——这正是环拍/转台高重叠采集把 LBP 顶成瓶颈的原因。车载沿路径推进时每面通常只有 2–5 个候选，不会触发这个问题。

---

## 二、优化 1：候选视图截断

最初用环境变量试了四个变体（含按质量比例的自适应截断），确定固定 top-K 优于自适应后改为正式参数，再用参数化版本复测 `0 / 8 / 10`。

### 最终参数实测（`--max-candidate-views`）

| `--max-candidate-views` | 保留视图 | TextureMesh | 视图选择 | atlas | patches | 接缝边 | 视图质量比 | 纹理图 |
|------------------------:|---------:|------------:|---------:|------:|--------:|-------:|-----------:|-------:|
| `0`（OpenMVS 原始行为） | 13.34 | 3m39s | 3m34s | 5.2s | 31,346 | 310,711 | 0.6784 | 2 |
| **`10`（本项目默认）** | 9.75 | **2m28s** | 2m21s | 7.0s | 37,310 | **345,439** | 0.7073 | **2** |
| `8` | 7.97 | 2m16s | 2m7s | 9.1s | 45,023 | 388,537 | **0.7343** | 2 |

「视图质量比」= 每个面实际选中视图的 quality ÷ 该面在**未截断**候选集里的最佳 quality，越接近 1 越好。

三个轴完全单调：候选视图越多 → 接缝越少、patch 越少，但单面视图质量越低。选 `10` 而非 `8` 的理由是接缝相对基线只增加 **11.2%**（`8` 是 **25.0%**），即 `10` 把接缝增量砍掉一半，而代价只有约 12s。

需要注意这 12s **接近重复运行噪声**：同一份 `8` 配置两次实测为 2m16s 和 2m7s（差 9s），所以「`10` 比 `8` 慢 8.8%」这个精度靠不住，只能说略慢。结构指标可靠得多——同配置两次 patch 数 45,003 vs 45,023（差 0.04%），远小于 `8` 与 `10` 之间的 17% 差距，因此接缝和质量比的单调趋势是可信的。

`10` 也让 atlas 阶段更快（7.0s vs 9.1s），因为 patch 少 17%——再次印证 patch 数直接驱动 atlas 成本。

### 早期四变体对照（环境变量版，含自适应）

| 变体 | 保留视图 | 墙上总时 | 视图选择 | atlas | patches | 视图质量比 | 纹理图 |
|------|---------:|--------:|---------:|------:|--------:|-----------:|-------:|
| 不截断 | 13.34 | 266s | 3m33s | 5.1s | 31,353 | 0.6784 | 2 |
| **固定 top-8** | 7.97 | **175s** | 1m58s | 8.7s | 45,003 | 0.7343 | **2** |
| 自适应 ratio=0.6 | 3.52 | 193s | 1m13s | 1m4.8s | 139,463 | 0.8867 | 3 |
| 自适应 ratio=0.8 | 3.06 | 234s | **1m10s** | 1m48.4s | 176,563 | **0.8996** | 3 |

### 三条关键读数

**1. 截断不降低视图质量，反而提高。** 0.6784 → 0.7073（`10`）→ 0.7343（`8`），自适应更高到 0.8996；拿到「自己最佳视图」的面数从 934,555 升到 999,751（`10`）/ 1,084,078（`8`）。原因是 Potts 平滑项本就会牺牲单面质量换 patch 紧凑——[SceneTexture.cpp:73](../3rd/openMVS-2.4.0/libs/MVS/SceneTexture.cpp#L73) 里不一致罚 1，而 data cost 被 `fRatioDataSmoothness`（默认 0.1）缩放到 [0, 0.1]，**一条接缝的代价等于 10 个最差 data cost**。候选集变小后 LBP 更难做这种妥协，于是更贴近纯 data-cost 最优。所以「+17.7% 能量」全部来自 smoothness 项，不是 data 项。

**2. 代价是 patch 碎片化，且是超线性的。** patch 数就是「标签一致的相邻面」连通分量个数（[SceneTexture.cpp:1305-1345](../3rd/openMVS-2.4.0/libs/MVS/SceneTexture.cpp#L1305)）。候选集是硬约束——`SetDataCost` 是唯一注册标签的入口，集合外的视图对该面**不存在**而非「代价高」，所以邻居想要的标签不在集合里时接缝是被迫产生的。切边只涨 3.0×（310k → 938k）而 patch 涨 5.6×（31k → 177k）：切割密度越接近渗流阈值，大块会突然碎成大量小块，平均 patch 从 109 面掉到 19 面。

**3. 调更小反而更慢。** 自适应 ratio=0.8 的视图选择阶段是四者最快（1m10s，比不截断快 3.05×），但 patch 合并是 O(patch²)（[SceneTexture.cpp:2079](../3rd/openMVS-2.4.0/libs/MVS/SceneTexture.cpp#L2079)），atlas 阶段从 5.1s 飙到 1m48s，总时间反而比 top-8 慢 34%，且需要 **3 张** 8192² 纹理图（填充率下降，下游显存和 draw call 都增加）。

另外，比例阈值在这个场景区分度很低：ratio 0.8 → 0.6 只把保留视图从 3.06 提到 3.52，340 万面里 3,403,644 个都塌到下限 3。quality 正比于投影面积、同面在不同视角下分布很陡，「≥60% 最佳」和「≥80% 最佳」几乎一样严格——实际生效的是下限而非比例。这也是不采用自适应方案的原因之一。

---

## 三、优化 2：`FaceOutlierDetection` 并行化

`ListCameraFaces` 末尾会对每个面做离群视图剔除（[SceneTexture.cpp:606-613](../3rd/openMVS-2.4.0/libs/MVS/SceneTexture.cpp#L606)），原本是串行 `for`。这段在本项目配置下**确实会执行**：管线没有传 `--outlier-threshold`，用的是 app 默认 `6e-2`（`> 0` 即启用）。

它在高重叠场景下比车载重得多：[SceneTexture.cpp:897](../3rd/openMVS-2.4.0/libs/MVS/SceneTexture.cpp#L897) 有 `if (faceDatas.size() <= minInliers) return false;`（`minInliers = 4`），车载下每面 2–5 个视图，多数面在这里直接返回；本数据集平均 13.34 个视图，绝大多数面都要进入最多 10 轮的 Eigen 3×3 协方差 + `FullPivLU` 求逆。

**可安全并行的依据**（均从代码确认）：`FaceOutlierDetection` 是 `const` 成员函数，只读写传入的 `faceDatas` 形参，不引用任何成员状态（`scene.` / `images` / `faces[` / `vertices` / `faceNormals` / `this->` 均无命中），每次迭代作用于 `facesDatas` 的不同元素，返回值在原串行版本里本就被忽略。因此不需要任何 critical section、锁或 reduction。

用 `schedule(dynamic, 1024)`：每面成本高度不均（少视图的面立即返回，其余跑满 10 轮迭代），静态划分会导致线程负载失衡；chunk 取 1024 是为了在 340 万次极短迭代上摊薄调度开销。

### 实测（`--max-candidate-views 10`，12 线程，同一 mesh）

| | `FaceOutlierDetection` | TextureMesh 总计 |
|---|---:|---:|
| 串行 | 13.49s | 2m28.9s |
| **并行（12 线程）** | **1.05s** | **2m16.5s** |
| 加速 | **12.8×** | 省 12.4s |

12.8× / 12 线程 ≈ 1.07 —— 超过线性的部分是测量噪声，实际就是近线性，符合「完全独立、无同步」的预期。

### 结果一致性

三次运行的结构指标（同一 mesh、同一参数）：

| | patches | 接缝边 | 视图质量比 | 拿到最佳视图 |
|---|---:|---:|---:|---:|
| 串行 | 37,321 | 345,446 | 0.7073 | 999,735 |
| **并行** | 37,315 | 345,443 | 0.7073 | 999,743 |
| 此前 cand10（串行） | 37,310 | 345,439 | 0.7073 | 999,751 |

差异 ≤0.03%。

> **不能声称逐位一致**，因为 TextureMesh 在本次改动之前就已经是非确定性的：`ListCameraFaces` 的 OpenMP 循环里，各线程按调度顺序往 `facesDatas` 追加候选（`faceDatas.back()`），候选**顺序**随线程调度变化，进而影响按 quality 排序时的并列打破。上表第一行和第三行是**完全相同的串行代码**跑两次，patches 就差了 11（37,321 vs 37,310）——这是既有行为，与本次并行化无关。因此判据是「差异落在既有抖动量级内」，实测满足。

---

## 四、实现

### OpenMVS 侧（3 个文件）

- [libs/MVS/SceneTexture.cpp](../3rd/openMVS-2.4.0/libs/MVS/SceneTexture.cpp)：`MeshTexture::FaceViewSelection` 和 `Scene::TextureMesh` 增加 `maxCandidateViews` 形参；data cost 设置处按 quality 取前 K 个。用复用的下标数组 + `std::partial_sort`，**不拷贝也不修改 `facesDatas`**（后续 `GenerateTexture` 和质量统计仍需完整候选集），也不额外堆分配。另加两行统计（候选视图数、选中视图质量比、接缝边数），`--verbosity 3` 及以上可见。
- [libs/MVS/Scene.h](../3rd/openMVS-2.4.0/libs/MVS/Scene.h)：`TextureMesh` 声明加 `unsigned maxCandidateViews=0`，放在 `views` 之前。默认 0 = 上游原始行为，因此 Viewer / PythonWrapper / Tests 三个既有调用点无需改动。
- [apps/TextureMesh/TextureMesh.cpp](../3rd/openMVS-2.4.0/apps/TextureMesh/TextureMesh.cpp)：新增 `--max-candidate-views`（默认 0）。
- [libs/MVS/SceneTexture.cpp](../3rd/openMVS-2.4.0/libs/MVS/SceneTexture.cpp)（优化 2）：`ListCameraFaces` 末尾的 `FaceOutlierDetection` 循环改为 `#pragma omp parallel for schedule(dynamic, 1024)`，并加计时器。保留了非 OpenMP 构建下的串行分支（`#else`）。无新增参数。

vendored 工具保持上游默认（0），由本项目 config 承载 `10` —— 与 `texture_patch_packing_heuristic`（本项目 100 / OpenMVS 3）同一约定。

### 管线侧

| 层 | 改动 |
|----|------|
| [Config.h](../src/cpp/pipeline/Config.h) | `int textureMaxCandidateViews = 10;` |
| [Config.cpp](../src/cpp/pipeline/Config.cpp) | JSON `texture_max_candidate_views` + CLI `--texture-max-candidate-views` |
| [ReconstructionPipeline.cpp](../src/cpp/pipeline/ReconstructionPipeline.cpp) | 传 `--max-candidate-views` 给 TextureMesh |
| [config/reconstruction.json](../config/reconstruction.json) | `"texture_max_candidate_views": 10` + 注释 |
| [config/reconstruction-fast.json](../config/reconstruction-fast.json) | `"texture_max_candidate_views": 8`（速度优先档） |
| [scripts/reconstruct.sh](../scripts/reconstruct.sh) | `MVS_TEXTURE_MAX_CANDIDATE_VIEWS` |
| [src/python/mvs_io/run.py](../src/python/mvs_io/run.py) | `--texture-max-candidate-views` |

测试：[config_test.cpp](../tests/cpp/config_test.cpp) 覆盖 CLI / JSON / 默认值三条路径，[pipeline_command_test.cpp](../tests/cpp/pipeline_command_test.cpp) 断言参数出现在 TextureMesh 命令行。`mvs_config_test` 和 `mvs_pipeline_command_test` 均通过。

---

## 五、复现

在已有的 `scene_dense.mvs` + `scene_mesh.ply` 上直接跑，不重跑上游阶段：

```bash
docker-compose run --rm mvs bash /workspace/scripts/ab_texture_truncation.sh \
  /workspace/outputs/<run-name> 0 8 10
# 日志：outputs/<run-name>/trunc-ab/cand{0,8,10}.log
```

`0` 变体复现了打补丁前的基线（3m39s vs 3m38s，质量比 0.6784 一致，31,346 vs 31,353 patches，接缝 310,711 vs 310,719），确认参数化重构和统计插桩本身无副作用。`8` 变体复现了早期 top-8 结果（2m16s vs 2m7s，质量比 0.7343 一致，45,023 vs 45,003 patches）——约 9s 的差异落在调度噪声范围内。

环境：Intel Xeon Gold 6226R（64 核）、Quadro RTX 6000、376 GB RAM；41 图 / 2,854,366 稠密点 / 3,406,279 面；2026-08-10。

---

## 六、仍待目视确认

上述质量判断都是**代理指标**（视图质量比、接缝边数、纹理图数量），不是目视结论。默认值 `10` 的接缝数比基线高 11%（`8` 高 25%），且当前 seam leveling 默认关闭（[config/reconstruction.json](../config/reconstruction.json) 里因标定板数据的饱和色块问题关掉），接缝没有后处理兜底，所以可见性需要在 3D 里确认：

```bash
meshlab /data/taoguo/mvs-workspace/outputs/data-ext4/openmvs/scene_texture_cand0.ply
meshlab /data/taoguo/mvs-workspace/outputs/data-ext4/openmvs/scene_texture_cand10.ply
meshlab /data/taoguo/mvs-workspace/outputs/data-ext4/openmvs/scene_texture_cand8.ply
```

重点看金属面高光过渡和加工面上的接缝。若 `10` 仍有可见接缝，可再调大到 12–16（接缝继续减少，提速相应变小）；若看不出差别，用 `8` 能再省约 12s。

---

## 七、后续可做

1. ~~**并行化 `FaceOutlierDetection`**~~ —— 已完成，见第三节（13.49s → 1.05s）。
2. **拆解 `ListCameraFaces` 的 critical section**（[SceneTexture.cpp:535](../3rd/openMVS-2.4.0/libs/MVS/SceneTexture.cpp#L535)）：一个巨大临界区包住 27M 像素循环，是该阶段并行度上不去的根因。改成 thread-local 累积 + merge。
3. **修 patch 合并的 O(n²)**（[SceneTexture.cpp:2079](../3rd/openMVS-2.4.0/libs/MVS/SceneTexture.cpp#L2079)）：按 label 分桶 + 空间索引。修掉之后自适应截断路线才有重新评估的价值。
4. **`max_threads` 12 → 48**：机器 64 核，LBP 的三个 `#pragma omp parallel for` 直接受益，与本优化叠加。
