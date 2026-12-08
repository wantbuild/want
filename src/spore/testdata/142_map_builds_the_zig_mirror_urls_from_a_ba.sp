.tarballName = (String "zig-x86_64-linux-0.17.0-dev.2131+d08989840.tar.xz")
.mirrors = ((#List String) ["https://a.example/zig", "https://b.example"])
.urls = \() (#List String) { (#map mirrors \(m: String) String { (#concat (#concat m "/") tarballName) }) }

