; asyncio.inc - _asyncio and event-loop object layouts

%ifndef ASYNCIO_INC
%define ASYNCIO_INC

%include "object.inc"

; Async task object (for event loop)
struc AsyncTask
    OB_HEAD
    .coro:         resq 1  ; +24: PyGenObject* (coroutine)
    .result:       resq 1  ; +32: result Value
    .pad_result:   resq 1  ; +40: alignment / reserved
    .exception:    resq 1  ; +48: exception or NULL
    ; +56 must line up with PyGenObject.gi_return_value: op_send reads that
    ; offset on whatever object a coroutine yielded, a task included.
    .send_value:   resq 1  ; +56: Value to send on next resume
    .pad_send:     resq 1  ; +64: alignment / reserved
    .done:         resd 1  ; +72: 0=pending, 1=done
    .cancelling:   resd 1  ; +76: 1=cancel requested
    .n_waiters:    resd 1  ; +80: number of waiters
    ; Non-zero while this task is in the ready queue.  Prevents duplicate
    ; enqueueing, which would overwrite .next and truncate the queue.
    .queued:       resd 1  ; +84
    .waiters:      resq 1  ; +88: ptr to AsyncTask*[] array
    .waiters_cap:  resd 1  ; +96: waiters array capacity
    .pad2:         resd 1  ; +100
    .next:         resq 1  ; +104: ready queue linkage
    .ts_sec:       resq 1  ; +112: timespec seconds (for uring timeout SQE)
    .ts_nsec:      resq 1  ; +120: timespec nanoseconds
endstruc

; The awaitable _asynciocore.wait_fd() hands back: it yields the IO_WAIT
; sentinel once, which suspends the running task on the descriptor, and is
; exhausted after that.  The Python stream layer is built on it.
struc IOWaitAwaitable
    OB_HEAD
    .fd_events:  resq 1  ; +24: fd | (poll mask << 32), the sentinel payload
    .yielded:    resd 1  ; +32: 0 = not yet, 1 = done
    .pad:        resd 1  ; +36
endstruc

; Sleep awaitable object (for asyncio.sleep)
struc SleepAwaitable
    OB_HEAD
    .delay_ns:  resq 1  ; +24
    .yielded:   resd 1  ; +32: 0=not yet, 1=done
    .pad:       resd 1  ; +36
endstruc

; asyncio.gather()'s awaitable.
;
; Waits on each already-enqueued task in turn while all tasks run concurrently
; on the event loop; the order only determines which result is collected first.
;
; +56 must line up with PyGenObject.gi_return_value: op_send reads that offset
; on the exhaustion path, the same reason WaitForAwaitable does.
struc GatherAwaitable
    OB_HEAD
    ; A plain ap_malloc'd AsyncTask*[], each entry owned, NOT a list: this
    ; object is not GC-visible, and a collection that ran while only this
    ; field referenced a list freed it under us.  Tasks are not collectable,
    ; so raw pointers to them are safe -- the same reason WaitForAwaitable
    ; keeps its inner_task raw.
    .ga_tasks:        resq 1  ; +24
    .ga_count:        resq 1  ; +32: how many
    .ga_index:        resq 1  ; +40: the task being waited on
    .ga_flags:        resq 1  ; +48: 1 = return_exceptions
    .gi_return_value: resq 1  ; +56: the results list, as a Value
    .ga_state:        resq 1  ; +64: 0 running, 1 finished
endstruc

; WaitFor awaitable object (for asyncio.wait_for)
struc WaitForAwaitable
    OB_HEAD
    .inner_task:      resq 1  ; +24: AsyncTask* being waited on
    .timeout_ns:      resq 1  ; +32: timeout in nanoseconds
    .state:           resd 1  ; +40: 0=init, 1=yielded, 2=done
    .pad:             resd 1  ; +44
    ; +48 is reserved padding so gi_return_value below aligns at +56 with
    ; PyGenObject.gi_return_value, which op_send reads generically on exhaustion.
    .unused:          resq 1  ; +48
    .gi_return_value: resq 1  ; +56: result Value (matches PyGenObject offset)
endstruc

; ReadAwaitable — awaitable for stream.read(n)
struc ReadAwaitable
    OB_HEAD
    .fd:        resd 1  ; +24: socket fd
    .nbytes:    resd 1  ; +28: bytes to read
    .yielded:   resd 1  ; +32: 0=not yet, 1=done
    .pad:       resd 1  ; +36
endstruc

; WriteAwaitable — awaitable for stream.write(data)
struc WriteAwaitable
    OB_HEAD
    .fd:        resd 1  ; +24: socket fd
    .pad1:      resd 1  ; +28
    .data:      resq 1  ; +32: string Value (INCREF'd)
    .yielded:   resd 1  ; +40: 0=not yet, 1=done
    .pad2:      resd 1  ; +44
endstruc

; DrainAwaitable — awaitable for stream.drain()
struc DrainAwaitable
    OB_HEAD
    .fd:        resd 1  ; +24: socket fd
    .yielded:   resd 1  ; +28: 0=not yet, 1=done
endstruc

; _asyncio.Future — native asyncio Future object (heaptype over object).
; Begins with PyInstanceObject's header (PyObject BRC header + inst_dict)
; so type_from_parts's tp_dictoffset=24 and subclass __slots__/__dict__ work
; identically to _io.FileIO and _io.BytesIO.
FUT_STATE_PENDING   equ 0
FUT_STATE_CANCELLED equ 1
FUT_STATE_FINISHED  equ 2

struc PyFutureObject
    OB_HEAD
    .inst_dict:          resq 1  ; +24: instance __dict__ (tp_dictoffset = 24)
    .fut_loop:           resq 1  ; +32: event loop (owned Value, 0 = uninitialized)
    .fut_callback0:      resq 1  ; +40: first done callback (owned Value, or 0)
    .fut_context0:       resq 1  ; +48: first callback context (owned Value, or 0)
    .fut_callbacks:      resq 1  ; +56: list of (cb, ctx) tuples for 2nd+ (owned, or 0)
    .fut_exception:      resq 1  ; +64: exception (owned Value, or 0)
    .fut_exception_tb:   resq 1  ; +72: saved traceback (owned Value, or 0)
    .fut_result:         resq 1  ; +80: result (owned Value, or 0)
    .fut_source_tb:      resq 1  ; +88: source traceback list (owned Value, or 0)
    .fut_cancel_msg:     resq 1  ; +96: cancel message (owned Value, or 0)
    .fut_cancelled_exc:  resq 1  ; +104: saved CancelledError (owned Value, or 0)
    .fut_state:          resd 1  ; +112: FUT_STATE_*
    .fut_log_tb:         resd 1  ; +116: 1 if unretrieved exception should be logged
    .fut_blocking:       resd 1  ; +120: 1 if _asyncio_future_blocking is True
    .fut_pad:            resd 1  ; +124: alignment pad (total 128)
endstruc

; _asyncio.Task — native asyncio Task, subclassing _asyncio.Future.
; Prefix matches PyFutureObject byte-for-byte so every Future method works
; directly on Task instances and Task subclasses.
struc PyTaskObject
    OB_HEAD
    .inst_dict:          resq 1  ; +24
    .fut_loop:           resq 1  ; +32
    .fut_callback0:      resq 1  ; +40
    .fut_context0:       resq 1  ; +48
    .fut_callbacks:      resq 1  ; +56
    .fut_exception:      resq 1  ; +64
    .fut_exception_tb:   resq 1  ; +72
    .fut_result:         resq 1  ; +80
    .fut_source_tb:      resq 1  ; +88
    .fut_cancel_msg:     resq 1  ; +96
    .fut_cancelled_exc:  resq 1  ; +104
    .fut_state:          resd 1  ; +112
    .fut_log_tb:         resd 1  ; +116
    .fut_blocking:       resd 1  ; +120
    .fut_pad:            resd 1  ; +124
    .task_fut_waiter:    resq 1  ; +128: awaited Future (owned Value, or 0)
    .task_coro:          resq 1  ; +136: wrapped coroutine (owned Value, or 0)
    .task_name:          resq 1  ; +144: name str or int counter (owned Value, or 0)
    .task_context:       resq 1  ; +152: contextvars.Context (owned Value, or 0)
    .task_must_cancel:   resd 1  ; +160: 1 if next step must throw CancelledError
    .task_log_destroy:   resd 1  ; +164: 1 if pending task logs on __del__
    .task_num_cancels:   resd 1  ; +168: cancellation request count
    .task_pad:           resd 1  ; +172: alignment pad (total 176)
endstruc

; _asyncio.FutureIter — iterator returned by Future.__await__ / Future.__iter__.
; gi_return_value sits at +56 (matching PyGenObject.gi_return_value) so op_send
; and builtin_next_fn read the Future's result directly when tp_iternext exhausts.
struc PyFutureIterObject
    OB_HEAD
    .fi_future:          resq 1  ; +24: PyFutureObject* (owned, 0 once exhausted/closed)
    .fi_pad1:            resq 1  ; +32
    .fi_pad2:            resq 1  ; +40
    .fi_pad3:            resq 1  ; +48
    .gi_return_value:    resq 1  ; +56: result Value for op_send exhaustion (owned, or 0)
endstruc                         ; 64 bytes

; _asyncio.TaskStepMethWrapper — callable scheduled via loop.call_soon for Task._step
struc PyTaskStepWrapperObject
    OB_HEAD
    .sw_task:            resq 1  ; +24: PyTaskObject* (owned)
    .sw_arg:             resq 1  ; +32: exception Value or 0 (owned)
    .sw_eager:           resq 1  ; +40: 1 when invoked from eager_start (skips enter/leave)
endstruc                         ; 48 bytes

; Callable bound wrapper for Task._wakeup (used in add_done_callback)
struc PyTaskWakeupObject
    OB_HEAD
    .tw_task:            resq 1  ; +24: PyTaskObject* (owned)
endstruc                         ; 32 bytes

%endif ; ASYNCIO_INC
