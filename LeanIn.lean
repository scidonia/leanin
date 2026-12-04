module

public import Std
public import LeanIn.Async
public import LeanIn.Data.Deque
public import LeanIn.Data.Ring
public import LeanIn.Data.Slots
public import LeanIn.Model.Inject
public import LeanIn.Model.Multi
public import LeanIn.Model.Pool
public import LeanIn.Model.Scheduler
public import LeanIn.Model.Service
public import LeanIn.Runtime.Basic
public import LeanIn.Runtime.Blocking
public import LeanIn.Runtime.Clock
public import LeanIn.Runtime.Io
public import LeanIn.Runtime.Leaf
public import LeanIn.Runtime.Net
public import LeanIn.Runtime.Multi
public import LeanIn.Runtime.Time
public import LeanIn.Runtime.VM
public import LeanIn.Net
public import LeanIn.Sched.Basic
public import LeanIn.Sched.Executor
public import LeanIn.Sched.Pool
public import LeanIn.Sched.Scheduler
public import LeanIn.Task.Basic
public import LeanIn.Task.Error
public import LeanIn.Task.Registry
public import LeanIn.Task.Send
public import LeanIn.Task.Sync
public import LeanIn.Theory.Bridge
public import LeanIn.Theory.World

/-!
# `LeanIn`

The library's root module: the concurrency toolkit — the runtime, the scheduler, the task and async interfaces,
the data structures, and the model and theory that verify them. `import LeanIn` brings the toolkit in; it does
not bring in `LeanIn.Http`.

The HTTP/1.1 codec — the runtime-neutral H1 core — together with the server, handler layer and compatibility
shims under `LeanIn/Http/` are a separate optional Lake library target, `LeanIn.Http`, and no module of this
library imports them. A plain `lake build` compiles the default library and not the HTTP modules;
`lake build LeanIn.Http` compiles them on demand. The executable roots live under `LeanIn/Exe/` and the
scenario harnesses under `LeanIn/Test/`; neither is part of the `LeanIn` library.
-/
