// fs.sp is a sibling of build.sp in the "build" package. The FS type and the
// pick/fileAt helpers were consolidated into build.sp so they can call spawn
// directly (cross-file body references are not yet resolved by the compiler).
// This file is kept so the "build" package keeps both its source files.
