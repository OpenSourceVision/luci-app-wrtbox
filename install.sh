#!/bin/sh
# =============================================================================
#  luci-app-wrtbox 一键安装脚本（OpenWrt 25+ / apk）
#
#  路由器上远程一键执行（SSH 里直接贴）：
#    wget -qO- https://cdn.jsdelivr.net/gh/OpenSourceVision/luci-app-wrtbox@main/install.sh | sh
#    wget -qO- https://raw.githubusercontent.com/OpenSourceVision/luci-app-wrtbox/main/install.sh | sh
#
#  下载到本地时：
#    sh install.sh
#    sh install.sh -n                 演练：只打印动作，不修改系统
#    sh install.sh --tag 261206_1145  安装指定 Release
#    sh install.sh --cdn https://ghfast.top/   指定加速前缀
#
#  参数：
#    -y, --yes          兼容参数（一键安装默认无需确认）
#    -n, --dry-run      演练模式：只打印，不下载、不安装
#    --tag <tag>        指定 Release 标签，默认 latest
#    --cdn <prefix>     指定 GitHub 加速前缀（如 https://ghfast.top/）
#    --direct           仅直连 GitHub，不走加速镜像
#    --no-i18n          不安装中文语言包
#    -h, --help         显示帮助
#  环境变量 WRTBOX_CDN 与 --cdn 等价。
#
#  流程：解析最新 Release（GitHub API，失败时回退 releases.atom +
#  expanded_assets）→ 直连或镜像下载 apk（校验 API 提供的 SHA256）
#  → apk add 安装主包与中文语言包 → 自检。镜像列表与 core-manager.sh 保持一致。
# =============================================================================

set -u

REPO="OpenSourceVision/luci-app-wrtbox"
API_BASE="https://api.github.com/repos/${REPO}"
GH_BASE="https://github.com/${REPO}"
DEFAULT_CDNS="https://ghfast.top/ https://gh-proxy.com/ https://gh-proxy.org/ https://ghproxy.net/ https://gh.llkk.cc/ https://ghproxy.cc/ https://mirror.ghproxy.com/ https://gh.ddlc.top/ https://v6.gh-proxy.com/ https://edgeone.gh-proxy.com/"

DRY=0
YES=0
TAG=""
CDN=""
DIRECT=0
NO_I18N=0
API_PREFIX=""
WORK_DIR=""

MAIN_NAME=""
MAIN_URL=""
MAIN_SHA=""
I18N_NAME=""
I18N_URL=""
I18N_SHA=""
SELECTED_TAG=""

info() { printf '%s\n' "$*"; }
step() { printf '\n[%s] %s\n' "$1" "$2"; }
warn() { printf '  ! %s\n' "$*"; }
ok()   { printf '  + %s\n' "$*"; }
die()  { printf '错误：%s\n' "$*" >&2; exit 1; }

usage() {
	cat <<'EOF'
luci-app-wrtbox 一键安装脚本（OpenWrt 25+ / apk）

用法：
  wget -qO- <raw-url>/install.sh | sh [-s -- 参数...]
  sh install.sh [参数...]

参数：
  -y, --yes          兼容参数（默认无需确认）
  -n, --dry-run      演练：只打印动作，不下载、不安装
  --tag <tag>        指定 Release 标签，默认 latest
  --cdn <prefix>     指定加速前缀（如 https://ghfast.top/）
  --direct           仅直连 GitHub，不走加速镜像
  --no-i18n          不安装中文语言包
  -h, --help         显示本帮助

示例：
  wget -qO- https://raw.githubusercontent.com/OpenSourceVision/luci-app-wrtbox/main/install.sh | sh
  wget -qO- https://raw.githubusercontent.com/OpenSourceVision/luci-app-wrtbox/main/install.sh | sh -s -- -n
  sh install.sh --tag 261206_1145 --cdn https://ghfast.top/
EOF
}

while [ $# -gt 0 ]; do
	case "$1" in
		-y|--yes) YES=1; shift ;;
		-n|--dry-run) DRY=1; shift ;;
		--tag)
			[ $# -ge 2 ] || die "--tag 需要一个版本标签"
			TAG=$2; shift 2 ;;
		--tag=*) TAG=${1#--tag=}; shift ;;
		--cdn)
			[ $# -ge 2 ] || die "--cdn 需要一个加速前缀"
			CDN=$2; shift 2 ;;
		--cdn=*) CDN=${1#--cdn=}; shift ;;
		--direct) DIRECT=1; shift ;;
		--no-i18n) NO_I18N=1; shift ;;
		-h|--help) usage; exit 0 ;;
		*) die "未知参数：$1（用 -h 查看用法）" ;;
	esac
done

if [ -n "$TAG" ]; then
	case "$TAG" in
		*[!A-Za-z0-9._-]*) die "非法 Release 标签：$TAG" ;;
	esac
fi

[ -z "$CDN" ] && CDN="${WRTBOX_CDN:-}"
if [ -n "$CDN" ]; then
	PREFIXES="$CDN"
elif [ "$DIRECT" = 1 ]; then
	PREFIXES="direct"
else
	PREFIXES="direct $DEFAULT_CDNS"
fi

# 给原始 https URL 加镜像前缀；direct 表示不加前缀
mirror_url() {
	case "$1" in
		""|direct) printf '%s' "$2" ;;
		*) printf '%s/%s' "${1%/}" "$2" ;;
	esac
}

HAS_CURL=0
command -v curl >/dev/null 2>&1 && HAS_CURL=1

http_get() {
	_url=$1; _out=$2; _timeout=$3
	if [ "$HAS_CURL" = 1 ]; then
		curl -fsSL --connect-timeout "$_timeout" --max-time "$((_timeout * 6))" \
			"$_url" -o "$_out" 2>/dev/null
	else
		wget -q -T "$_timeout" -t 1 -O "$_out" "$_url" 2>/dev/null
	fi
}

# 从 GitHub API 的 JSON 中按资产提取 name|sha256|browser_download_url
parse_api() {
	awk '
		/^[[:space:]]*"name":/ {
			line=$0
			sub(/^.*"name":[[:space:]]*"/, "", line)
			sub(/",?[[:space:]]*$/, "", line)
			name=line; digest=""; next
		}
		/^[[:space:]]*"digest":/ {
			line=$0
			sub(/^.*"digest":[[:space:]]*"sha256:/, "", line)
			sub(/".*$/, "", line)
			digest=line; next
		}
		/^[[:space:]]*"browser_download_url":/ {
			line=$0
			sub(/^.*"browser_download_url":[[:space:]]*"/, "", line)
			sub(/",?[[:space:]]*$/, "", line)
			if (name ~ /\.apk$/) print name "|" digest "|" line
		}
	' "$1"
}

entry_field() {
	printf '%s' "$1" | awk -F'|' -v n="$2" '{print $n}'
}

# ---------------------------------------------------------------- 1. 查环境
step "1/4" "检查环境"
if ! command -v apk >/dev/null 2>&1; then
	die "未找到 apk 包管理器；本脚本仅支持 OpenWrt 25+（apk）"
fi
if [ "$DRY" = 1 ]; then
	ok "演练模式：只打印将执行的操作"
else
	ok "包管理器：apk"
fi

WORK_DIR="/tmp/wrtbox-install.$$"
mkdir -p "$WORK_DIR" || die "无法创建临时目录 $WORK_DIR"
trap 'rm -rf "$WORK_DIR"' EXIT INT TERM

# ------------------------------------------------------------ 2. 解析 Release
step "2/4" "获取最新 Release 信息"

API_URL="${API_BASE}/releases/latest"
[ -n "$TAG" ] && API_URL="${API_BASE}/releases/tags/${TAG}"

API_FILE="$WORK_DIR/release.json"
for p in $PREFIXES; do
	u=$(mirror_url "$p" "$API_URL")
	if ! http_get "$u" "$API_FILE" 10 || [ ! -s "$API_FILE" ]; then
		continue
	fi
	entries=$(parse_api "$API_FILE")
	main_entry=$(printf '%s\n' "$entries" | grep -E '^luci-app-wrtbox-[^|]+\.apk\|' | head -n 1)
	[ -n "$main_entry" ] || continue

	MAIN_NAME=$(entry_field "$main_entry" 1)
	MAIN_SHA=$(entry_field "$main_entry" 2)
	MAIN_URL=$(entry_field "$main_entry" 3)
	i18n_entry=$(printf '%s\n' "$entries" | grep -E '^luci-i18n-wrtbox-zh-cn-[^|]+\.apk\|' | head -n 1)
	if [ -n "$i18n_entry" ]; then
		I18N_NAME=$(entry_field "$i18n_entry" 1)
		I18N_SHA=$(entry_field "$i18n_entry" 2)
		I18N_URL=$(entry_field "$i18n_entry" 3)
	fi
	SELECTED_TAG=$(sed -n 's/.*"tag_name":[[:space:]]*"\([^"]*\)".*/\1/p' "$API_FILE" | head -n 1)
	[ -n "$SELECTED_TAG" ] || SELECTED_TAG="$TAG"
	API_PREFIX=$p
	break
done

# API 全部不通时回退到 releases.atom + expanded_assets 页面
if [ -z "$MAIN_URL" ]; then
	warn "GitHub API 不可用，尝试网页回退"
	fb_tag=$TAG
	if [ -z "$fb_tag" ]; then
		for p in $PREFIXES; do
			u=$(mirror_url "$p" "${GH_BASE}/releases.atom")
			http_get "$u" "$WORK_DIR/releases.atom" 10 || continue
			fb_tag=$(grep -oE '/releases/tag/[^"<]+' "$WORK_DIR/releases.atom" |
				head -n 1 | sed 's#.*/releases/tag/##')
			[ -n "$fb_tag" ] && break
		done
	fi
	if [ -n "$fb_tag" ]; then
		for p in $PREFIXES; do
			u=$(mirror_url "$p" "${GH_BASE}/releases/expanded_assets/${fb_tag}")
			http_get "$u" "$WORK_DIR/assets.html" 10 || continue
			names=$(grep -oE 'luci-(app|i18n)-wrtbox[a-zA-Z0-9._-]*\.apk' "$WORK_DIR/assets.html" | sort -u)
			main_name=$(printf '%s\n' "$names" | grep -E '^luci-app-wrtbox-[0-9.]+\.apk$' | head -n 1)
			[ -n "$main_name" ] || continue
			i18n_name=$(printf '%s\n' "$names" | grep -E '^luci-i18n-wrtbox-zh-cn-[0-9.]+\.apk$' | head -n 1)
			MAIN_NAME=$main_name
			MAIN_URL="${GH_BASE}/releases/download/${fb_tag}/${main_name}"
			MAIN_SHA=""
			if [ -n "$i18n_name" ]; then
				I18N_NAME=$i18n_name
				I18N_URL="${GH_BASE}/releases/download/${fb_tag}/${i18n_name}"
				I18N_SHA=""
			fi
			SELECTED_TAG=$fb_tag
			API_PREFIX=$p
			break
		done
	fi
fi

[ -n "$MAIN_URL" ] || die "无法获取 Release 信息；请检查网络，或加 --cdn https://ghfast.top/ 重试"

ok "Release：${SELECTED_TAG:-latest}"
ok "主包：${MAIN_NAME}"
[ -z "$I18N_NAME" ] || [ "$NO_I18N" = 1 ] || ok "语言包：${I18N_NAME}"
[ -n "$MAIN_SHA" ] || warn "未取得 SHA256，将改用 apk 归档完整性校验"

# -------------------------------------------------------------- 3. 下载 apk
step "3/4" "下载安装包"

# 优先复用已连通的源，再依次尝试直连与其余镜像
DL_ORDER="$API_PREFIX direct $DEFAULT_CDNS"
if [ -n "$CDN" ] || [ "$DIRECT" = 1 ]; then
	DL_ORDER="$PREFIXES"
fi

download_apk() {
	_name=$1; _url=$2; _sha=$3
	_dest="$WORK_DIR/$_name"
	_tried=" "
	for p in $DL_ORDER; do
		case " $_tried " in *" $p "*) continue ;; esac
		_tried="$_tried $p "
		u=$(mirror_url "$p" "$_url")
		if [ "$DRY" = 1 ]; then
			printf '  - 下载 %s\n' "$u"
			return 0
		fi
		printf '  尝试：%s\n' "$u"
		http_get "$u" "$_dest" 20 || { rm -f "$_dest"; continue; }
		[ -s "$_dest" ] || { rm -f "$_dest"; continue; }
		if [ -n "$_sha" ]; then
			got=$(sha256sum "$_dest" 2>/dev/null | awk '{print $1}')
			if [ "$got" != "$_sha" ]; then
				warn "SHA256 不匹配，换下一个源"
				rm -f "$_dest"
				continue
			fi
		elif ! tar -tzf "$_dest" >/dev/null 2>&1; then
			warn "不是有效的 apk 归档，换下一个源"
			rm -f "$_dest"
			continue
		fi
		ok "下载完成：$_name"
		return 0
	done
	warn "所有下载源均失败：$_name"
	return 1
}

download_apk "$MAIN_NAME" "$MAIN_URL" "$MAIN_SHA" || die "主包下载失败，安装中止"

if [ "$NO_I18N" != 1 ] && [ -n "$I18N_URL" ]; then
	download_apk "$I18N_NAME" "$I18N_URL" "$I18N_SHA" ||
		warn "中文语言包下载失败，将继续安装主包"
fi

# ---------------------------------------------------------------- 4. 安装
step "4/4" "安装"

install_apk() {
	_name=$1
	_file="$WORK_DIR/$_name"
	if [ "$DRY" = 1 ]; then
		printf '  - apk add --allow-untrusted /tmp/wrtbox-install.<pid>/%s\n' "$_name"
		return 0
	fi
	apk add --allow-untrusted "$_file" >"$WORK_DIR/apk.log" 2>&1
	_rc=$?
	sed 's/^/    /' "$WORK_DIR/apk.log"
	return $_rc
}

install_apk "$MAIN_NAME" || die "主包安装失败"

if [ "$NO_I18N" != 1 ] && [ -n "$I18N_NAME" ] && { [ "$DRY" = 1 ] || [ -f "$WORK_DIR/$I18N_NAME" ]; }; then
	install_apk "$I18N_NAME" || warn "中文语言包安装失败，主包已安装"
fi

if [ "$DRY" = 0 ]; then
	if apk info -e luci-app-wrtbox >/dev/null 2>&1; then
		ok "luci-app-wrtbox 安装完成"
		info "打开 LuCI → 服务 → WRTBox 即可配置"
	else
		warn "未能在 apk 中查到 luci-app-wrtbox，请检查上方安装输出"
	fi
fi
