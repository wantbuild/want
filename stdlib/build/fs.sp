// fs.sp is a sibling of build.sp in the "build" package. The FS type and the
// pick/fileAt helpers were consolidated into build.sp so they can call spawn
// directly. Cross-file references within a module now resolve, so this file
// could hold the FS type and helpers again; it is kept so the "build" package
// keeps both its source files.
