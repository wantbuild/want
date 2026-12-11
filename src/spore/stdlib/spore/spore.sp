/// spore is the language's own core package: the types that describe the
/// compiler's built-in forms, rather than a domain.
///
/// Files is the value `#embedFiles` produces: one `(relative path, contents)`
/// pair for every file under the embedded directory, sorted by path. The path
/// is relative to the embedded directory and carries no leading slash, so a
/// caller can mount each entry in a filesystem at that path.
.Files = (#List (#Product String String))
