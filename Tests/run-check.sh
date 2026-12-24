#!/bin/bash
# EPUB 解析自检：在 Mac 上直接跑，不用模拟器
set -e
cd "$(dirname "$0")/.."
BIN="${TMPDIR:-/tmp}/reader-check"
swiftc -Onone -o "$BIN" Reader/Zip.swift Reader/Epub.swift Reader/TextBook.swift Tests/main.swift
"$BIN"

FINGERPRINT_BIN="${TMPDIR:-/tmp}/reader-fingerprint-check"
swiftc -Onone -o "$FINGERPRINT_BIN" Reader/ContentFingerprint.swift Tests/ContentFingerprintCheck.swift
"$FINGERPRINT_BIN"

BACKUP_ZIP_BIN="/tmp/reader-backup-zip-check"
swiftc -Onone -o "$BACKUP_ZIP_BIN" Reader/Zip.swift Tests/BackupZipCheck.swift
"$BACKUP_ZIP_BIN"

BACKUP_SERVICE_BIN="/tmp/reader-backup-service-check"
swiftc -Onone -o "$BACKUP_SERVICE_BIN" Reader/Book.swift Reader/Highlight.swift Reader/Zip.swift Reader/RestoreRecovery.swift Reader/BackupService.swift Tests/BackupServiceCheck.swift
"$BACKUP_SERVICE_BIN"

PDF_SEARCH_BIN="/tmp/reader-pdf-search-check"
swiftc -parse-as-library -Onone -framework PDFKit -framework AppKit -o "$PDF_SEARCH_BIN" Reader/PDFTextSearch.swift Tests/PDFTextSearchCheck.swift
"$PDF_SEARCH_BIN"

ANCHOR_BIN="${TMPDIR:-/tmp}/reader-anchor-model-check"
swiftc -Onone -o "$ANCHOR_BIN" Reader/Book.swift Reader/Highlight.swift Tests/ReadingAnchorModelCheck.swift
"$ANCHOR_BIN"

DELETION_BIN="${TMPDIR:-/tmp}/reader-deletion-check"
swiftc -Onone -o "$DELETION_BIN" Reader/Book.swift Reader/Highlight.swift Reader/BookDeletionTransaction.swift Tests/BookDeletionTransactionCheck.swift
"$DELETION_BIN"

IMPORT_BIN="${TMPDIR:-/tmp}/reader-import-check"
swiftc -Onone -o "$IMPORT_BIN" Reader/Book.swift Reader/Highlight.swift Reader/BookImportTransaction.swift Tests/BookImportTransactionCheck.swift
"$IMPORT_BIN"

RECOVERY_BIN="${TMPDIR:-/tmp}/reader-deletion-recovery-check"
swiftc -Onone -o "$RECOVERY_BIN" Reader/Book.swift Reader/Highlight.swift Reader/DeletionRecovery.swift Tests/DeletionRecoveryCheck.swift
"$RECOVERY_BIN"

RESTORE_RECOVERY_BIN="${TMPDIR:-/tmp}/reader-restore-recovery-check"
swiftc -Onone -o "$RESTORE_RECOVERY_BIN" Reader/Book.swift Reader/Highlight.swift Reader/RestoreRecovery.swift Tests/RestoreRecoveryCheck.swift
"$RESTORE_RECOVERY_BIN"

POSITION_BIN="/tmp/reader-position-check"
swiftc -Onone -o "$POSITION_BIN" Reader/ReadingPosition.swift Tests/ReadingPositionCheck.swift
"$POSITION_BIN"
