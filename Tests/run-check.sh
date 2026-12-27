#!/bin/bash
# EPUB 解析自检：在 Mac 上直接跑，不用模拟器
set -e
cd "$(dirname "$0")/.."
CHECK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/stillread-check.XXXXXXXX")"
trap 'rm -rf -- "$CHECK_DIR"' EXIT
export CFFIXED_USER_HOME="$CHECK_DIR/home" TMPDIR="$CHECK_DIR"
mkdir -p "$CFFIXED_USER_HOME" "$CHECK_DIR/recovery-home" "$CHECK_DIR/import-home"
TEXT_SOURCES=(Reader/Zip.swift Reader/Epub.swift Reader/TextBook.swift Reader/BookSearch.swift Reader/ContentFingerprint.swift)
BACKUP_SOURCES=(Reader/Book.swift Reader/Highlight.swift Reader/Zip.swift Reader/RestoreRecovery.swift Reader/BackupService.swift Reader/ContentFingerprint.swift)
BIN="${TMPDIR:-/tmp}/reader-check"
swiftc -Onone -o "$BIN" "${TEXT_SOURCES[@]}" Tests/main.swift
"$BIN"

FINGERPRINT_BIN="${TMPDIR:-/tmp}/reader-fingerprint-check"
swiftc -Onone -o "$FINGERPRINT_BIN" Reader/ContentFingerprint.swift Tests/ContentFingerprintCheck.swift
"$FINGERPRINT_BIN"

BACKUP_ZIP_BIN="$CHECK_DIR/reader-backup-zip-check"
swiftc -Onone -o "$BACKUP_ZIP_BIN" Reader/Zip.swift Tests/BackupZipCheck.swift
"$BACKUP_ZIP_BIN"

BACKUP_SERVICE_BIN="$CHECK_DIR/reader-backup-service-check"
swiftc -Onone -o "$BACKUP_SERVICE_BIN" "${BACKUP_SOURCES[@]}" Tests/BackupServiceCheck.swift
"$BACKUP_SERVICE_BIN"

swiftc -Onone -o "$CHECK_DIR/reader-recovery-flow-check" "${BACKUP_SOURCES[@]}" Tests/RecoveryFlowCheck.swift
CFFIXED_USER_HOME="$CHECK_DIR/recovery-home" "$CHECK_DIR/reader-recovery-flow-check"

PDF_SEARCH_BIN="$CHECK_DIR/reader-pdf-search-check"
swiftc -parse-as-library -Onone -framework PDFKit -framework AppKit -o "$PDF_SEARCH_BIN" Reader/Book.swift Reader/PDFTextSearch.swift Tests/PDFTextSearchCheck.swift
"$PDF_SEARCH_BIN"

ANCHOR_BIN="${TMPDIR:-/tmp}/reader-anchor-model-check"
swiftc -Onone -o "$ANCHOR_BIN" Reader/Book.swift Reader/Highlight.swift Tests/ReadingAnchorModelCheck.swift
"$ANCHOR_BIN"

swiftc -Onone -o "$CHECK_DIR/highlight-web-check" Reader/Book.swift Reader/Highlight.swift Tests/HighlightWebCheck.swift
"$CHECK_DIR/highlight-web-check"

DELETION_BIN="${TMPDIR:-/tmp}/reader-deletion-check"
swiftc -Onone -o "$DELETION_BIN" Reader/Book.swift Reader/Highlight.swift Reader/BookDeletionTransaction.swift Tests/BookDeletionTransactionCheck.swift
"$DELETION_BIN"

IMPORT_BIN="${TMPDIR:-/tmp}/reader-import-check"
swiftc -Onone -o "$IMPORT_BIN" Reader/Book.swift Reader/Highlight.swift Reader/BookImportTransaction.swift Reader/ImportService.swift Reader/RestoreRecovery.swift "${TEXT_SOURCES[@]}" Tests/BookImportTransactionCheck.swift
CFFIXED_USER_HOME="$CHECK_DIR/import-home" "$IMPORT_BIN"

RECOVERY_BIN="${TMPDIR:-/tmp}/reader-deletion-recovery-check"
swiftc -Onone -o "$RECOVERY_BIN" Reader/Book.swift Reader/Highlight.swift Reader/DeletionRecovery.swift Tests/DeletionRecoveryCheck.swift
"$RECOVERY_BIN"

RESTORE_RECOVERY_BIN="${TMPDIR:-/tmp}/reader-restore-recovery-check"
swiftc -Onone -o "$RESTORE_RECOVERY_BIN" Reader/Book.swift Reader/Highlight.swift Reader/RestoreRecovery.swift Tests/RestoreRecoveryCheck.swift
"$RESTORE_RECOVERY_BIN"

swiftc -Onone -o "$CHECK_DIR/text-book-check" "${TEXT_SOURCES[@]}" Tests/TextBookCheck.swift
"$CHECK_DIR/text-book-check"

swiftc -Onone -o "$CHECK_DIR/reading-stats-check" Reader/ReadingStats.swift Tests/ReadingStatsCheck.swift
"$CHECK_DIR/reading-stats-check"

swiftc -Onone -o "$CHECK_DIR/book-search-check" "${TEXT_SOURCES[@]}" Tests/BookSearchCheck.swift
"$CHECK_DIR/book-search-check"

swiftc -Onone -o "$CHECK_DIR/speech-state-check" Reader/SpeechService.swift Tests/SpeechStateCheck.swift
"$CHECK_DIR/speech-state-check"

POSITION_BIN="$CHECK_DIR/reader-position-check"
swiftc -Onone -o "$POSITION_BIN" Reader/ReadingPosition.swift Tests/ReadingPositionCheck.swift
"$POSITION_BIN"
