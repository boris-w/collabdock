#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="CollabDock"
VERSION="${VERSION:-0.3.0}"
OUT_DIR="${ROOT_DIR}/build"
APP_BUNDLE="${OUT_DIR}/${APP_NAME}.app"
DMG_PATH="${OUT_DIR}/${APP_NAME}-${VERSION}.dmg"
STAGING_DIR="${OUT_DIR}/dmg-staging"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

# 暂存目录里的 App 只是打包用的临时副本。LaunchServices 会登记它见过的每个 App，
# 删除目录并不会撤销登记；同一 bundle id 的残留登记可能让通知中心拿到旧图标（见 AGENTS.md）。
# 所以删除前先注销，成功、失败或中断时都清理。
cleanup_staging() {
  if [[ -d "${STAGING_DIR}/${APP_NAME}.app" && -x "${LSREGISTER}" ]]; then
    "${LSREGISTER}" -u "${STAGING_DIR}/${APP_NAME}.app" >/dev/null 2>&1 || true
  fi
  rm -rf "${STAGING_DIR}"
}

if [[ ! -d "${APP_BUNDLE}" ]]; then
  "${ROOT_DIR}/scripts/package-app.sh"
fi

echo "[CollabDock] Staging DMG contents..."
cleanup_staging
rm -f "${DMG_PATH}"
trap cleanup_staging EXIT
mkdir -p "${STAGING_DIR}"
cp -R "${APP_BUNDLE}" "${STAGING_DIR}/${APP_NAME}.app"
ln -s /Applications "${STAGING_DIR}/Applications"

echo "[CollabDock] Creating compressed DMG at ${DMG_PATH}..."
hdiutil create \
  -volname "${APP_NAME}" \
  -srcfolder "${STAGING_DIR}" \
  -ov \
  -format UDZO \
  "${DMG_PATH}"

cleanup_staging

SHA256="$(shasum -a 256 "${DMG_PATH}" | awk '{print $1}')"
echo "[CollabDock] DMG ready: ${DMG_PATH}"
echo "[CollabDock] SHA256:    ${SHA256}"
