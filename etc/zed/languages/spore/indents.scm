; Indent inside Spore delimiters.
"(" @indent
")" @outdent
"[" @indent
"]" @outdent
"{" @indent
"}" @outdent

; A lambda head is the start of an indented construct.
(lambda "\\" @indent)