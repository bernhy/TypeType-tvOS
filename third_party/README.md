# Third-party source dependencies

## libvpx 1.17.0

- Upstream: https://github.com/webmproject/libvpx
- Tag: `v1.17.0`
- Commit: `6df3ec34557879fff673706f4a1d9fbd0f3a6f0e`
- Original upstream Git tree: `f83d33a1ba18b3a203e43596b5223042b62417a3`

`libvpx/` contains the complete, unmodified upstream source tree, including
`LICENSE` and `PATENTS`. The app build compiles a private copy under
`.build/vp9/appletvos`; the tvOS configuration patch is applied only there.
The build requires no upstream download. The binary cache includes the source
contents, platform toolchain and build script. License and patent notices
remain bundled in the app.

To update, review the new upstream release and security fixes, replace the
entire vendored tree with the chosen tag's contents (including executable
modes and notices), update the version/commit in this document and
`scripts/build-libvpx-tvos.sh`, and verify the device build and decoder
benchmarks. Do not copy upstream Git metadata or modify the vendor tree
during a build.
