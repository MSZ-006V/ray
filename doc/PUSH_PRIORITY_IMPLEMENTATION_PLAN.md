# PushManager Fixed Priority 实现方案

## 一、需求概述

在 `fetch_task.options(...).remote(...)` 调用时传入自定义参数 `priority`，使该参数一路透传到 C++ 的 `PushManager::ScheduleRemainingPushes()`，从而实现 **fixed priority** 调度：**高优先级任务的对象的 chunks 优先发完，再发送低优先级任务的对象的 chunks**。

当前 `ScheduleRemainingPushes()` 使用 **round-robin**，对所有 active push 轮流发送 chunk。

---

## 二、数据流分析

### 2.1 当前调用链路

```
[Python] fetch_task.options(scheduling_strategy=...).remote("large", large_ref, ...)
    ↓
[Core Worker] 提交 TaskSpec 到 GCS / 目标 Raylet
    ↓
[Raylet] HandleRequestWorkerLeause → QueueAndScheduleTask → LocalTaskManager
    ↓
[LocalTaskManager] RequestTaskDependencies(task_id, deps, {name, is_retry})
    ↓
[DependencyManager] object_manager_.Pull(required_objects, TASK_ARGS, task_key)
    ↓
[ObjectManager / PullManager] 存储 BundlePullRequest(objects, task_key)
    ↓
[PullManager::Tick] 当对象 location 已知 → send_pull_request_(object_id, producer_node_id)
    ↓
[ObjectManager::SendPullRequest] 构造 PullRequest{object_id, node_id}，发给 Producer
    ↓
[Producer ObjectManager::HandlePull] 收到 PullRequest → Push(object_id, node_id)
    ↓
[ObjectManager::Push → PushObjectInternal] push_manager_->StartPush(dest_id, obj_id, num_chunks, send_fn)
    ↓
[PushManager::ScheduleRemainingPushes] 按 round-robin 选择下一个要发送 chunk 的 push
```

### 2.2 关键发现

1. **Pull 由 Consumer 发起**：Compute 节点的 PullManager 向 Data 节点的 ObjectManager 发送 PullRequest。
2. **Push 由 Producer 触发**：Data 节点收到 PullRequest 后调用 `Push(object_id, node_id)`。
3. **当前缺失**：
   - `PullRequest` 只有 `object_id`、`node_id`，无 `priority`；
   - `send_pull_request_` 回调签名为 `void(ObjectID, NodeID)`，无 priority 参数；
   - `BundlePullRequest` 只有 `task_key`（任务名 + is_retry），无数值 priority；
   - `TaskSpec` 无 `pull_priority` 字段；
   - Python `options()` 无 `pull_priority`。

---

## 三、可行性评估

### 3.1 合理性

- **符合场景**：多任务同时拉大对象时，高优先级任务的对象应优先传输完成。
- **与现有逻辑兼容**：仅在多 push 竞争时生效；单 push 时行为不变。
- **可扩展**：默认 priority 可用 0 表示，向后兼容。

### 3.2 可行性

| 层级 | 可行性 | 说明 |
|------|--------|------|
| Proto 扩展 | 高 | PullRequest、TaskSpec 加 optional 字段即可 |
| Python API | 中 | 需在 options 中增加 `pull_priority` |
| C++ 链路 | 高 | 各层接口增加参数，透传即可 |
| PushManager 调度 | 高 | 用 priority 排序 `push_requests_with_chunks_to_send_` 后调度 |

### 3.3 模糊点与设计选择

1. **同一对象被多任务请求时的 priority**  
   - 建议：取所有依赖该对象的任务中 **最高** priority。
   - 最终实现选择：取所有依赖该对象的任务中 **最高** priority。

2. **GET_REQUEST / WAIT_REQUEST 的 priority**  
   - 建议：使用固定值（如 0），与未显式设置 priority 的任务一致。
   - 最终实现选择：使用默认值0

3. **priority 数值约定**  
   - 建议：数值越大优先级越高，与常见约定一致。
   - 最终实现选择：数值越大优先级越高

---

## 四、详细修改步骤

### 步骤 1：Proto 修改

**文件**：`src/ray/protobuf/object_manager.proto`

```diff
 message PullRequest {
   bytes node_id = 1;
   bytes object_id = 2;
+  // Optional. Higher value = higher priority. Default 0.
+  optional int64 pull_priority = 3;
 }
```

**文件**：`src/ray/protobuf/common.proto`（TaskSpec 区域，约 490 行后）

```diff
   optional uint64 num_streaming_generator_returns = 37;
+  // Optional pull priority for object transfer. Higher = higher priority. Default 0.
+  optional int64 pull_priority = 38;
```

重新生成 protobuf C++ 和 Python 代码（按项目现有流程）。

---

### 步骤 2：PushManager 修改

**文件**：`src/ray/object_manager/push_manager.h`

- `StartPush` 增加 `int64_t priority = 0` 参数。
- `PushState` 增加 `int64_t priority` 成员。
- `push_requests_with_chunks_to_send_` 中每个元素的存储增加 priority（或通过 PushState 持有）。

**文件**：`src/ray/object_manager/push_manager.cc`

- `StartPush` 接收并保存 `priority`。
- `ScheduleRemainingPushes`：在调度前按 `priority` **降序** 对 `push_requests_with_chunks_to_send_` 排序，再按当前逻辑依次 `SendOneChunk`。

**数据结构建议**：保持 `std::list<std::pair<PushID, PushState *>>`，在 `PushState` 中存 `priority`，排序时用 `std::list::sort` 或先复制到 `vector` 排序再迭代。

---

### 步骤 3：ObjectManager 修改

**文件**：`src/ray/object_manager/object_manager.h`

- `Push(object_id, node_id)` 增加 `int64_t priority = 0`。
- `PushLocalObject`、`PushFromFilesystem`、`PushObjectInternal` 同样增加 `priority`。
- `send_pull_request` 回调改为 `void(ObjectID, NodeID, int64_t)` 或增加重载。

**文件**：`src/ray/object_manager/object_manager.cc`

- 在构造函数中，将 `send_pull_request` 与 `SendPullRequest` 绑定，并传入 priority（需要 PullManager 能传出 priority）。
- `SendPullRequest` 改为 `SendPullRequest(object_id, client_id, priority)`，在 `PullRequest` 中设置 `pull_priority`。
- `HandlePull` 读取 `request.pull_priority()`，传给 `Push(object_id, node_id, priority)`。
- `Push` → `PushObjectInternal` → `push_manager_->StartPush(..., priority)`。

---

### 步骤 4：PullManager 修改

**文件**：`src/ray/object_manager/pull_manager.h`

- `BundlePullRequest` 增加 `int64_t priority`。
- `send_pull_request_` 改为 `void(const ObjectID &, const NodeID &, int64_t priority)`。
- `Pull` 增加 `int64_t priority = 0` 参数。

**文件**：`src/ray/object_manager/pull_manager.cc`

- `Pull` 接收 `priority`，传入 `BundlePullRequest`。
- 在 `PullFromRandomLocation` 中调用 `send_pull_request_(object_id, node_id, priority)` 时，需要从 `ObjectPullRequest` 或所属 `BundlePullRequest` 获取 priority。
- `ObjectPullRequest` 与多个 `bundle_request_ids` 关联，可从对应 `BundlePullRequest` 中取 **最大** priority 传出。

---

### 步骤 5：ObjectManagerInterface 与 DependencyManager

**文件**：`src/ray/object_manager/object_manager.h`

- `ObjectManagerInterface::Pull` 签名增加 `int64_t priority = 0`。

**文件**：`src/ray/object_manager/object_manager.cc`

- `ObjectManager::Pull` 实现增加 `priority` 并传给 `pull_manager_->Pull`。
- 构造函数中的 `send_pull_request` 需要能接收 priority：PullManager 内部要能查询每个 object 的 priority，再传给回调。可考虑将回调改为 `void(ObjectID, NodeID, int64_t priority)`。

---

### 步骤 6：DependencyManager 与 LocalTaskManager

**文件**：`src/ray/raylet/dependency_manager.h`

- `RequestTaskDependencies` 增加 `int64_t pull_priority = 0` 参数。

**文件**：`src/ray/raylet/dependency_manager.cc`

- `RequestTaskDependencies` 将 `pull_priority` 传给 `object_manager_.Pull(..., pull_priority)`。

**文件**：`src/ray/raylet/local_task_manager.cc`

- 调用 `RequestTaskDependencies` 时传入 `task.GetTaskSpecification().GetPullPriority()`（需在 TaskSpecification 中实现）。

---

### 步骤 7：TaskSpecification 修改

**文件**：`src/ray/common/task/task_spec.h` / `task_spec.cc`

- 增加 `GetPullPriority()`，读取 `task_spec_.pull_priority()`，未设置时返回 0。

---

### 步骤 8：Python API

**文件**：`python/ray/remote_function.py` 等

- 在 `RemoteFunctionOptions`、`ActorMethodOptions` 等中增加 `pull_priority: Optional[int] = None`。
- 提交 TaskSpec 时，若有 `pull_priority`，填入 `task_spec.pull_priority`。

**文件**：`python/ray/_private/client_mode_hook.py`、`ray.remote` 相关逻辑

- 确保 `options(pull_priority=10)` 能传递到 TaskSpec。

---

### 步骤 9：Benchmark 使用方式

**文件**：`benchmark/experiments/cross_node_pull.py`

```python
large_task = fetch_task.options(
    scheduling_strategy=strategy_compute,
    pull_priority=10,  # 高优先级
).remote("large", large_ref, cfg.LARGE_OBJECT_MB)

small_task = fetch_task.options(
    scheduling_strategy=strategy_compute,
    pull_priority=5,   # 低优先级
).remote("small", small_ref, cfg.SMALL_OBJECT_MB)

# 并行提交，观察 large 是否先完成
ray.get([large_task, small_task])
```

---

## 五、测试建议

1. **单元测试**：`push_manager_test.cc` 增加 priority 调度用例，验证高 priority 的 push 先完成。
2. **集成测试**：跨节点拉取场景下，高 priority 任务的 `pull_time_sec` 应小于低 priority。
3. **回归**：`pull_priority` 未设置时，行为与当前 round-robin 一致（需明确“未设置”时的排序规则，例如按插入顺序或 object_id）。

---

## 六、实现顺序建议

1. Proto 修改并重新生成。
2. PushManager：增加 priority 参数和排序逻辑。
3. ObjectManager：Push / HandlePull / SendPullRequest 传递 priority。
4. PullManager：BundlePullRequest 与 send_pull_request 携带 priority。
5. DependencyManager + LocalTaskManager：从 TaskSpec 读取并传递 priority。
6. TaskSpecification：实现 `GetPullPriority()`。
7. Python API：增加 `pull_priority` 选项。
8. Benchmark 更新与验证。

---

## 七、相关文件一览

| 层级 | 文件 |
|------|------|
| Proto | `object_manager.proto`, `common.proto` |
| PushManager | `push_manager.h`, `push_manager.cc` |
| ObjectManager | `object_manager.h`, `object_manager.cc` |
| PullManager | `pull_manager.h`, `pull_manager.cc` |
| Raylet | `dependency_manager.h/cc`, `local_task_manager.cc` |
| Common | `task_spec.h`, `task_spec.cc` |
| Python | `remote_function.py` 及 options 相关 |
| Benchmark | `cross_node_pull.py` |

---

## 八、注意事项

1. **多副本 / 重试**：同一 (object_id, node_id) 可能收到多次 PullRequest，建议用 **最高** priority 更新该 push 的 priority
    - 对于多次PullRequest，可以按照最高优先级刷新
2. **list 排序**：`push_requests_with_chunks_to_send_` 为 `std::list`，如需稳定排序，可先转为 `vector` 排序后再按序调度。
    - 最终实现选择：可以转为vector排序后再按照排序调度
3. **默认值**：所有未设置 priority 的路径统一用 0，保证兼容。
