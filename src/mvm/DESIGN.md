# MVM Virtual Machine Redesign

## Overview

This document outlines the redesign for the Mycelium Virtual Machine (`mvm`). The new design transitions the VM from a recursive, on-demand graph evaluator into a step-based, stack-oriented state machine. This change will enable incremental execution, proper stack traces, efficient inline value representations, and better error handling.

## API Methods

The VM will expose the following core methods:

*   `reset()`: Clears the current machine state, data stack, call stack, and intern pool, returning it to an uninitialized/reset state.
*   `setLazy[T](lazy: Lazy[T])`: Initializes the VM to execute a `Lazy` program. This method is generic over the `Lazy` type. **Constraint:** This can only be called if the VM is in a reset or uninitialized state.
*   `setApply[T, U](proc: Proc[T, U], args: T)`: Initializes the VM to execute a `Proc` application with the given arguments. This method is generic over the `Proc` and its argument types. **Constraint:** This can only be called if the VM is in a reset or uninitialized state.
*   `step(max_steps: usize) -> struct { steps_executed: usize, is_halted: bool }`: Advances the VM state machine by executing up to `max_steps` operations. It returns the number of steps actually executed and a boolean flag (`is_halted`) indicating whether the VM has finished execution (either by normal completion or by panicking).

## Execution State & Stack Traces

To support debugging and accurate error reporting, the VM must track where it is executing.

*   **Call Stack (`std.ArrayList(u32)`):** The VM will maintain an array list of `u32` values. Each entry in this list represents an index/position in the current program body (e.g., the current node being evaluated). As the VM enters new program bodies or functions, it pushes the position; as it returns, it pops. If the VM faults, this array list serves directly as the stack trace.

## Data Stack & Value Interning

The data model is shifting to a hybrid inline/interned stack approach to optimize memory and access times.

*   **Data Stack (`std.ArrayList(u32)`):** Intermediate evaluation values will be stored on a stack composed of `u32` values.
*   **Representation:**
    *   **Small Values:** Any type that fits within 32 bits (e.g., small integers, booleans, small bit-arrays) will be represented inline directly within the `u32` on the data stack.
    *   **Large Values:** Any type larger than 32 bits (e.g., large structs, lists, strings, AnyValue payloads) will be allocated in an **intern pool**. The `u32` stored on the data stack will instead serve as an index/handle pointing to the interned value in the pool.

## Halting, Panics, and Results

*   **Normal Halting:** When the VM halts successfully, the result of the root computation must be preserved and made accessible (e.g., via a `getResult()` method that reconstructs the final `AnyValue` from the top of the data stack and the intern pool).
*   **Panic Operation:** The VM will introduce internal support for a `panic` operation. Even though `panic` is not currently part of the ISA, the VM execution loop must handle it.
    *   Panicking will take an `AnyValue` argument representing the fault context or error payload.
    *   It will set the VM's internal state to `panicking`.
    *   It will store the provided `AnyValue` as the VM's fault value.
    *   It will immediately halt the machine (`is_halted = true`).

## Static Analysis and Optimizations

The VM execution loop will be optimized to skip unnecessary work.
*   **No-Op Elimination:** The VM will use the results of ahead-of-time static analysis to avoid executing instructions that have no runtime effect. For example, `CRAFT` instructions (which are primarily used for structural typing and do not alter the underlying bit representation) can be bypassed during the step-wise execution.
