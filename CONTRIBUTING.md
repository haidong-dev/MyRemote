# Contributing to MyRemote

Thanks for your interest in contributing to **MyRemote**!

## How to Contribute

1. Fork the repository and create a focused feature/fix branch.
2. Verify your build locally:
   - Server & Mac Host: `./build.sh`
   - iOS Client: `cd ios-app && xcodegen generate` and build in Xcode
   - macOS Client: `cd mac-client && ./build-mac-client.sh`
3. Make sure you never commit `.env` files, personal Apple Team IDs, certificates, or compiled binaries.
4. Open a concise Pull Request describing the motivation, changes, and how you tested them.

## Scope Note

MyRemote is focused primarily on the **macOS + iOS** native experience. Clean bug fixes, performance improvements, Metal/WebRTC optimizations, and documentation improvements are always welcome!
