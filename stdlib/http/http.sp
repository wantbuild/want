/// http is the VM-side HTTP package: the request protocol spoken over a
/// host-granted Client, the Session/connect abstraction on top of it, and the
/// doStringString/doFSString request wrappers.
///
/// A Client is one capability to make HTTP requests to a set of allowed URL
/// prefixes. A Session is a spore-level connection to one server: it bundles
/// a Client with the URL connect was given. Sessions are not capabilities
/// themselves; every request travels through the Client port, where the host
/// checks the session URL against the client's allowed prefixes.

/// Header is one request or reply header: a key and a value.
.Header = (#Struct {
	.key   = String
	.value = String
})

/// FS is a wantfs.Segment: an opaque ref to a filesystem, the same type as
/// build.FS. It is the body of a doFSString request.
.FS = (#Ref Opaque)

/// Credential is one secret-backed header the client sends with every
/// request: `header: prefix ++ secrets[key]`. The spec names only the
/// secrets-map key; the host resolves the value from the secrets granted to
/// the file, so it never enters the VM.
.Credential = (#Struct {
	.key    = String
	.header = String
	.prefix = String
})

/// ClientSpec is the configuration a `--http` client spec file evaluates to:
/// the URL prefixes the client may reach, the headers sent with every request,
/// and the secret-backed credentials resolved into headers. A spec file
/// imports this package and makes its unbound value a ClientSpec, so the loader
/// compiles it and gets exactly the structure it needs to build the client:
///
///   http = (#import "want:http")
///   (http.ClientSpec {
///       .allowed_prefixes = ["https://api.github.com/"]
///       .headers = [{.key = "Accept" .value = "application/json"}]
///       .credentials = [{.key = "GITHUB_TOKEN" .header = "authorization" .prefix = "Bearer "}]
///   })
.ClientSpec = (#Struct {
	.allowed_prefixes = (#List String)
	.headers          = (#List Header)
	.credentials      = (#List Credential)
})

/// Method is the HTTP request method. It mirrors the host's sys/http enum
/// (the same 3-bit values).
.Method = (#Enum 3 {GET, POST, PUT, DELETE, HEAD})

/// ReqString is a String-body request a caller builds: the method, the path
/// to append to the session URL, the request headers, and the body.
.ReqString = (#Struct {
	.method  = Method
	.path    = String
	.headers = (#List Header)
	.body    = String
})

/// ReqFS is an FS-body request a caller builds: like ReqString, but the body
/// is the root file of `fs`, which the host reads and streams.
.ReqFS = (#Struct {
	.method  = Method
	.path    = String
	.headers = (#List Header)
	.fs      = FS
})

/// StringReq/FSReq are the wire requests: the session URL the host checks,
/// plus the caller's request.
.StringReq = (#Struct {
	.url     = String
	.method  = Method
	.path    = String
	.headers = (#List Header)
	.body    = String
})

.FSReq = (#Struct {
	.url     = String
	.method  = Method
	.path    = String
	.headers = (#List Header)
	.fs      = FS
})

/// RespString is the response: the HTTP status code, the reply headers, and
/// the body as a String.
.RespString = (#Struct {
	.status  = B16
	.headers = (#List Header)
	.body    = String
})

/// StringJSONReq is a JSON request a caller builds: like ReqString, plus the
/// AnyType descriptor the 2xx response JSON is decoded into.
.StringJSONReq = (#Struct {
	.url      = String
	.method   = Method
	.path     = String
	.headers  = (#List Header)
	.body     = String
	.out_type = AnyType
})

/// FSJSONReq is an FS-body JSON request a caller builds: like StringJSONReq,
/// but the body is the root file of `fs`, read by the host.
.FSJSONReq = (#Struct {
	.url      = String
	.method   = Method
	.path     = String
	.headers  = (#List Header)
	.fs       = FS
	.out_type = AnyType
})

/// JSONResult is doStringJSON/doFSJSON's sensor: ok is a value of the
/// request's out_type, err is an AnyValue (the non-2xx body or a decode
/// error).
.JSONResult = (#TaggedUnion {
	.ok  = AnyValue
	.err = AnyValue
})

/// ClientReq/ClientResp are the Client port's protocol: one motor case per
/// request body format and response shape.
.ClientReq = (#TaggedUnion {
	.ReqString  = StringReq
	.ReqFS      = FSReq
	.StringJSON = StringJSONReq
	.FSJSON     = FSJSONReq
})

.ClientResp = (#TaggedUnion {
	.RespString = RespString
	.JSONResult = JSONResult
})

/// Client is a host-granted HTTP capability: one port per allowed set of URL
/// prefixes. Clients is the list a SinkCtx carries.
.Client  = (#Port ClientReq ClientResp)
.Clients = (#List Client)

/// Session is a spore-level connection to one server: a Client plus the URL
/// connect was given. It is a plain value, not a capability; requests travel
/// through the Client port.
.Session = (#Struct {
	.client = Client
	.url    = String
})

/// connect binds a Client to a URL, producing the Session every request uses.
/// The host re-checks the URL against the client's allowed prefixes on each
/// request, so a Session is only as powerful as the Client it wraps.
.connect = \(c: Client, url: String) Session {
	{.client = c .url = url}
}

mkStringReq = \(url: String, req: ReqString) StringReq {
	{.url = url .method = req.method .path = req.path .headers = req.headers .body = req.body}
}

mkFSReq = \(url: String, req: ReqFS) FSReq {
	{.url = url .method = req.method .path = req.path .headers = req.headers .fs = req.fs}
}

clientStringReq = \(req: StringReq) ClientReq {
	{.ReqString = req}
}

clientFSReq = \(req: FSReq) ClientReq {
	{.ReqFS = req}
}

mkStringJSON = \(url: String, req: ReqString, out_type: AnyType) StringJSONReq {
	{.url = url .method = req.method .path = req.path .headers = req.headers .body = req.body .out_type = out_type}
}

clientStringJSON = \(req: StringJSONReq) ClientReq {
	{.StringJSON = req}
}

mkFSJSON = \(url: String, req: ReqFS, out_type: AnyType) FSJSONReq {
	{.url = url .method = req.method .path = req.path .headers = req.headers .fs = req.fs .out_type = out_type}
}

clientFSJSON = \(req: FSJSONReq) ClientReq {
	{.FSJSON = req}
}

/// doStringString performs a String-body request on the session and returns
/// the String response. The sensor's only case is RespString, so case 0 is
/// the response.
.doStringString = \(s: Session, req: ReqString) RespString {
	resp = (#interact s.client (clientStringReq (mkStringReq s.url req)))

	(resp 0)
}

/// doFSString performs an FS-body request on the session and returns the
/// String response: the root file of `req.fs` becomes the request body, read
/// by the host so its bytes never enter the VM.
.doFSString = \(s: Session, req: ReqFS) RespString {
	resp = (#interact s.client (clientFSReq (mkFSReq s.url req)))

	(resp 0)
}

/// doStringJSON performs a String-body request and decodes a 2xx JSON response
/// into `out_type` (pass `(#anyType T)`). The sensor's JSONResult case (index
/// 1) is returned; its ok field is an instance of out_type, its err field an
/// AnyValue describing a non-2xx or decode failure.
.doStringJSON = \(s: Session, req: ReqString, out_type: AnyType) JSONResult {
	resp = (#interact s.client (clientStringJSON (mkStringJSON s.url req out_type)))

	(resp 1)
}

/// doFSJSON performs an FS-body request and decodes a 2xx JSON response into
/// `out_type` (pass `(#anyType T)`), like doStringJSON but reading the request
/// body from `req.fs`'s root file.
.doFSJSON = \(s: Session, req: ReqFS, out_type: AnyType) JSONResult {
	resp = (#interact s.client (clientFSJSON (mkFSJSON s.url req out_type)))

	(resp 1)
}
