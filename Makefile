# Accessibility checks against a live catalog-web (needs a saved login, see a11y-login)
A11Y_BASE_URL ?= https://dev.sweetrpg.com
# Override A11Y_STORAGE with a full path; only the default directory is chmod 700.
A11Y_DEFAULT_DIR := $(HOME)/.config/sweetrpg/
A11Y_STORAGE  ?= $(A11Y_DEFAULT_DIR)a11y-storage.json
export A11Y_BASE_URL
export A11Y_STORAGE

.PHONY: a11y a11y-login a11y-install

a11y-install:
	cd a11y && npm ci && npx playwright install chromium

# Opens a headed browser; log in as a submitter+reviewer, then close the window to save the session.
a11y-login: a11y-install
	mkdir -p "$(dir $(A11Y_STORAGE))"
	@if [ "$(dir $(A11Y_STORAGE))" = "$(A11Y_DEFAULT_DIR)" ]; then chmod 700 "$(A11Y_DEFAULT_DIR)"; fi
	umask 077 && cd a11y && npx playwright open --save-storage="$(A11Y_STORAGE)" "$(A11Y_BASE_URL)/catalog/my-submissions"
	chmod 600 "$(A11Y_STORAGE)"

a11y: a11y-install
	@test -s "$(A11Y_STORAGE)" || { echo "No saved login at $(A11Y_STORAGE). Run: make a11y-login"; exit 1; }
	cd a11y && (npx playwright test; status=$$?; node scripts/report.mjs; exit $$status)
	@echo "Report: a11y/report/findings.md (details: a11y/report/playwright/index.html)"
