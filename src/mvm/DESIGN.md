# MVM Virtual Machine Redesign

## Overview

This document outlines the redesign for the Mycelium Virtual Machine (`mvm`). The new design transitions the VM from a recursive, on-demand graph evaluator into a step-based, stack-oriented state machine. This change will enable incremental execution, proper stack traces, efficient inline value representations, and better error handling.

## API Methods

The VM will expose the following core methods:

-   `reset()`: Clears the current machine state, data stack, call stack, and intern pool, returning it to an uninitialized/reset state.
-   `setLazy[T](lazy: Lazy[T])`: Initializes the VM to execute a `Lazy` program. This method is generic over the `Lazy` type. **Constraint:** This can only be called if the VM is in a reset or uninitialized state.
-   `setApply[In, Out](proc: Proc[In, Out], args: In)`: Initializes the VM to execute a `Proc` application with the given arguments. This method is generic over the `Proc` and its argument types. **Constraint:** This can only be called if the VM is in a reset or uninitialized state.
-   `run(budget: Cost)`: Advances the VM state machine by executing up to `budget.steps` operations.  If the machine has halted, then state will be set.

## Data Stack & Value Interning

The data model is shifting to a hybrid inline/interned stack approach to optimize memory and access times.

-   **Data Stack (`std.ArrayList(u32)`):** Intermediate evaluation values will be stored on a stack composed of `u32` values.
-   **Representation:**
    -   **Small Values:** Any type that fits within 32 bits (e.g., small integers, booleans, small bit-arrays) will be represented inline directly within the `u32` on the data stack.
    -   **Large Values:** Any type larger than 32 bits (e.g., large structs, lists, strings, AnyValue payloads) will be allocated in an **intern pool**. The `u32` stored on the data stack will instead serve as an index/handle pointing to the interned value in the pool.
