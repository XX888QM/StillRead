#!/bin/bash
# EPUB 解析自检：在 Mac 上直接跑，不用模拟器
set -e
cd "$(dirname "$0")/.."
BIN="${TMPDIR:-/tmp}/reader-check"
swiftc -O -o "$BIN" Reader/Zip.swift Reader/Epub.swift Reader/TextBook.swift Tests/main.swift
"$BIN"
