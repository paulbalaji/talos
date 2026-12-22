#!/bin/sh
set -eu
cd "$(dirname "$0")"
mkdir -p dist/fonts
# Inline the sprite so WebKit resolves the Codex gradient inside <use>.
test -s ../src/dashboard_web/providers.svg
sed '/<body>/r ../src/dashboard_web/providers.svg' index.html > dist/index.html
install -m 644 site.css site.js helmet.svg share.png _headers dist/
install -m 644 ../src/dashboard_web/favicon.svg dist/
install -m 644 ../src/dashboard_web/fonts/* dist/fonts/
install -m 644 ../docs/dashboard-queue.png dist/
