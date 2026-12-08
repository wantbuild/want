.name = \(os: String, arch: String) String {
(#flatten (#list ["want_" os "_" arch]))
}

