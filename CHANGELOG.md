# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- Optional cash payment synchronization using the Square Payments API.
- Support for patron cash payments and point-of-sale cash purchases.
- Register-specific Square location assignments and activation boundaries.
- Persistent synchronization ledger with duplicate submission protection.
- Configuration safeguards, submission pause, and emergency stop controls.
- Cash payment reconciliation summary and transaction history.
- Command-line worker supporting preview, queue-only, and synchronization modes.
- Comprehensive administration, installation, and troubleshooting documentation.
- Automated tests covering configuration, queueing, submission, locking, and reconciliation.

### Security and safeguards

- Prevent automatic synchronization of historical payments.
- Validate original Koha transactions before submission.
- Preserve idempotency keys and submission history.
- Require manual review of uncertain payment outcomes.
- Restrict cash payment submissions to the Square Sandbox pending production readiness review.


## [0.1.1] - 2026-07-15

### Changed
- [#2] Extract inline JS from intranet_js to a separate static file

### Fixed
- [#3] Add idempotency guard to finalize_checkout to prevent double-charging
- [#4] Add x-koha-authorization (updatecharges permission) to API endpoints
- [#6] Replace homebrew _uuid (rand-based) with UUID module (/dev/urandom)

## [0.1.0] - 2026-07-15

### Added
- [#1] Align CI/CD with Rapido ILL release workflow
  - Automated version management via npm version (package.json)
  - Local KPZ builds via gulp (gulpfile.js)
  - Changelog automation scripts (stamp-changelog.pl, open-next-changelog.pl)
  - Docker-based KPZ builder in CI
  - Branch safety check (only release from main)
  - Upgrade path testing
  - JUnit test reporting
  - .editorconfig for consistent formatting

### Fixed
- [#1] Fix 00-load.t to scan from plugin root directory

## [0.0.3] - 2026-07-10

### Added
- Real-time payment status polling
- POS integration (auto-submits Koha POS form on success)
- Square Terminal device mapping via YAML configuration

## [0.0.0] - 2023-08-21

### Added
- This plugin, initial commit ;)
