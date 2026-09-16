# Spore
Spore is a programming language cosmetically resembling a LISP.

## Build Context
A spord build context is a mapping from arbitrary string paths to module sources.

## AST

### Intrinsics
Intrinsics are directives to the compiler to perform some basic action, like creating a definition, or importing another module, or defining constant data, or arranging for a computation to be performed at runtime.

All intrinsics start with `#`
Below are some examples
```spore
#import
#def
#list
#product
#loop
```

Whenever the user sees an intrinsic, they know they can't reason about the behavior using only their knowledge of the spore userspace, they have to look at the documentation for the intrinsic.

### Symbols
Symbols are used to refer to something else by name

Here are a few valid symbols
```spore
a
abc
abc123
```

### SExpr
SExpr are used for computation
```
(bits.b32Add 1 2)
```

They are also used for compiler directives
```
(#list 1 2 3 4)
(#product 1 "" ) => {1, ""} :: (#Product Bit, String)

(#import "asdfasdfasd")
```

### Comments
Comments start with `//` and extend to the next new line.
There are no multi-line comments in spore.

```
// this is a comment

/// As a convention, doc comments have ///, but the compiler doesn't care past the first //
```

### Array
Arrays are comma separated lists of nodes, enclosed in '[]'.
Arrays are used to construct Mycelium Arrays and Lists.
All of the nodes in an Array must evaluate to values of the same type.

Below are some examples of arrays
```
["a", "b", "c"]

[
  "a",
  "b", 
  "c",
]

[123, 456, 789]
```

### Tuples
Tuples are a comma separated list of nodes, enclosed in '{}'.
Unlike an Array, they do not need to be the same type.

```
{a, b, c}

{
  "a string",
  123,
  "note the trailing comma",
}
```

### Tables
Tables are comma separated lists of pairs, where a pair is expressed with a joining ':'
```
{
  "a": 123,
  "b": 456,
  "c": 789,
}
```

### Lambda
Lambdas are used to build procedures and closures 
```
// computes a + 2b
\{a: B32, b: B32} B32 {
  (#add a (#add b b))
}
```

### Lazy
```
\B32 { 1234 }
\String { "hello world" }
```

### Body
Body is a set of expressions enclosed in `{}`, without commas.
They are used to create scopes, and to delimit Lambda and Lazy nodes.

## Compiler
The compiler produces modules from either a set of files, or a single in-memory script.
 
### Module Roots
Each file is a forest of AST nodes.
These AST's are called the root AST nodes for the file.
A file can have any number of roots.
When compiling a module (from a set of files), no definition can be defined multiple times across the whole set of files.

At the top level only 4 intrinsics are allowed when compiling a module.

Import a module by path.
All of the modules public symbols are copied into the current file's scope prefixed with
the final element of the import path.
e.g. "path/to/mymodule" might produce symbols: `mymodule.aFunction` `mymodule.aConstant`
```spore
(#import "path/to/mymodule")
```

Creates a module level definition
```spore
(#def symbol "string value")     
```

creates a definition and makes it visible to importers of this module.
```spore
(#pub symbol "public export3ed string")     
```

Mark the entrypoint for the module, not all modules need to have entrypoints.
```spore
// equivalent to #pub where the symbol is the empty string.
(#main \{} String {"hello world"})    
```

When compiling a script, the last non-newline, non-comment AST in the script will be implicitly wrapped in `(#main <expr>)`.  Using a main in script mode is not allowed.
