#!/bin/sh
set -eu
cd "$(dirname "$0")"
mkdir -p dist/fonts
install -m 644 index.html site.css site.js helmet.svg _headers dist/
install -m 644 ../src/dashboard_web/favicon.svg ../src/dashboard_web/providers.svg dist/
install -m 644 ../src/dashboard_web/fonts/* dist/fonts/
install -m 644 ../docs/dashboard-queue.png dist/
