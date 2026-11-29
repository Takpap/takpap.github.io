#!/bin/bash

set -o pipefail

PROXY_HOST=127.0.0.1
PROXY_PORT=${PROXY_PORT:-1080}
PROXY_MODE=${PROXY_MODE:-auto}
case "$PROXY_MODE" in
    auto|on|off) ;;
    *) echo "❌ PROXY_MODE 必须是 auto、on 或 off！" >&2; exit 1 ;;
esac
if [[ ! $PROXY_PORT =~ ^[1-9][0-9]{0,4}$ ]] || (( PROXY_PORT > 65535 )); then
    echo "❌ PROXY_PORT 必须是 1 到 65535 之间的端口号！" >&2
    exit 1
fi
PROXY_URL="socks5h://$PROXY_HOST:$PROXY_PORT"

# 安装脚本自行选择代理，避免继承协议填错的代理设置。
unset http_proxy https_proxy all_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY no_proxy NO_PROXY

# 检查 root 权限
if [[ $EUID -ne 0 ]]; then
    echo "❌ 此脚本需要以 root 权限运行，请使用 sudo 运行！"
    exit 1
fi

# 识别包管理器及发行版对应的包名。
if command -v apt-get &> /dev/null; then
    PKG_MANAGER=apt-get
    PKG_UPDATE=(apt-get update)
    WHIPTAIL_PACKAGE=whiptail
    VIM_PACKAGE=vim
    GO_PACKAGE=golang-go
    PROXYCHAINS_PACKAGE=proxychains4
elif command -v dnf &> /dev/null || command -v yum &> /dev/null; then
    if command -v dnf &> /dev/null; then
        PKG_MANAGER=dnf
    else
        PKG_MANAGER=yum
    fi
    PKG_UPDATE=("$PKG_MANAGER" makecache)
    WHIPTAIL_PACKAGE=newt
    VIM_PACKAGE=vim-enhanced
    GO_PACKAGE=golang
    PROXYCHAINS_PACKAGE=proxychains-ng
else
    echo "❌ 找不到受支持的包管理器（apt-get、dnf、yum）。"
    exit 1
fi
PKG_INSTALL=("$PKG_MANAGER" install -y)

# 检查 whiptail 是否存在，若不存在则安装
if ! command -v whiptail &> /dev/null; then
    "${PKG_UPDATE[@]}" && "${PKG_INSTALL[@]}" "$WHIPTAIL_PACKAGE" || exit 1
    command -v whiptail &> /dev/null || { echo "❌ 安装 $WHIPTAIL_PACKAGE 后仍找不到 whiptail。"; exit 1; }
fi

# 用户选择安装的组件
CHOICES=$(whiptail --title "选择要安装的组件" --checklist \
"选择要安装的组件（使用空格键选择，Enter 确认）" 20 78 10 \
"proxychains4" "代理工具" OFF \
"zsh" "Zsh Shell" ON \
"oh-my-zsh" "Oh My Zsh 框架" ON \
"zsh-plugins" "Zsh 插件（自动补全和高亮）" ON \
"nodejs" "Node.js 和 npm" ON \
"codex" "OpenAI Codex CLI" OFF \
"bun" "Bun 运行时" ON \
"golang" "Go 编译器和工具链" ON \
"docker" "Docker 容器引擎" ON \
"caddy" "Caddy Web 服务器" ON 3>&1 1>&2 2>&3)

# 检查用户是否取消了选择
if [ $? -ne 0 ]; then
    echo "❌ 用户取消了操作，脚本退出！"
    exit 1
fi

if [[ $CHOICES == *"codex"* ]] &&
    { ! command -v node &> /dev/null || ! command -v npm &> /dev/null; }; then
    CHOICES="$CHOICES nodejs"
fi

TEMP_DIR=$(mktemp -d) || exit 1
trap 'rm -rf -- "$TEMP_DIR"' EXIT

# 先补齐常用命令和后续安装需要的工具。
MISSING_TOOLS=()
for tool in git unzip zip; do
    if ! command -v "$tool" &> /dev/null; then
        MISSING_TOOLS+=("$tool")
    fi
done
if ! command -v vim &> /dev/null; then
    MISSING_TOOLS+=("$VIM_PACKAGE")
fi
if [[ $CHOICES =~ oh-my-zsh|zsh-plugins|nodejs|codex|bun|docker|caddy ]]; then
    if ! command -v curl &> /dev/null; then
        MISSING_TOOLS+=(curl)
    fi
fi
if (( ${#MISSING_TOOLS[@]} > 0 )); then
    echo "📦 安装基础工具：${MISSING_TOOLS[*]}"
    "${PKG_UPDATE[@]}" && "${PKG_INSTALL[@]}" "${MISSING_TOOLS[@]}" ||
        { echo "❌ 安装基础工具失败！"; exit 1; }
fi

# 为运行脚本的账户补齐 Git 全局默认值，保留已有设置。
echo "⚙️ 设置 Git 全局默认值..."
GIT_HOST_NAME=$(hostname -s) || { echo "❌ 无法读取服务器主机名！"; exit 1; }
while read -r key value; do
    if ! git config --global --get "$key" > /dev/null; then
        git config --global "$key" "$value" ||
            { echo "❌ 设置 Git 配置 $key 失败！"; exit 1; }
    fi
done <<GIT_DEFAULTS
user.name $GIT_HOST_NAME
user.email takpap@qq.com
init.defaultBranch main
fetch.prune true
push.default simple
pull.rebase true
color.ui auto
alias.st status --short --branch
alias.co checkout
alias.br branch
alias.lg log --graph --oneline --decorate --all
GIT_DEFAULTS

# 下载代理独立于 proxychains4。软件包管理器的 HTTP 镜像仍然直连。
if [[ $PROXY_MODE != off && $CHOICES =~ oh-my-zsh|zsh-plugins|nodejs|codex|bun|docker|caddy ]]; then
    if curl -fsSL --connect-timeout 3 --max-time 8 --proxy "$PROXY_URL" \
        https://github.com/ -o /dev/null; then
        export HTTPS_PROXY="$PROXY_URL"
        echo "📡 HTTPS 下载使用 $PROXY_URL"
    elif [[ $PROXY_MODE == on ]]; then
        echo "❌ 无法通过 $PROXY_URL 访问 GitHub。请检查 SSH 反向转发后重试。"
        exit 1
    else
        echo "⚠️ $PROXY_URL 不可用，HTTPS 下载将直连。"
    fi
fi

if [[ $CHOICES == *"proxychains4"* ]]; then
    echo "📦 检查并配置 proxychains4..."
    if ! command -v proxychains4 &> /dev/null && ! command -v proxychains &> /dev/null; then
        "${PKG_UPDATE[@]}" && "${PKG_INSTALL[@]}" "$PROXYCHAINS_PACKAGE" ||
            { echo "❌ 无法从已启用的软件源安装 $PROXYCHAINS_PACKAGE。"; exit 1; }
    fi
    PROXYCHAINS_CONFIG=/etc/proxychains4.conf
    if [[ $PKG_MANAGER != apt-get ]]; then
        for config in /etc/proxychains.conf /etc/proxychains-ng/proxychains.conf /etc/proxychains4.conf; do
            if [[ -f $config ]]; then
                PROXYCHAINS_CONFIG=$config
                break
            fi
        done
    fi
    [[ -f $PROXYCHAINS_CONFIG ]] || { echo "❌ 找不到 proxychains 配置文件。"; exit 1; }
    # 使用所选的单一 SOCKS5 端点，保留代理列表前的配置。
    awk -v proxy="socks5 $PROXY_HOST $PROXY_PORT" '
        /^[[:space:]]*\[ProxyList\][[:space:]]*$/ { print; print proxy; found = 1; next }
        !found || /^[[:space:]]*(#|$)/ { print }
        END { if (!found) { print "[ProxyList]"; print proxy } }
    ' "$PROXYCHAINS_CONFIG" > "$TEMP_DIR/proxychains4.conf" || exit 1
    if ! cmp -s "$PROXYCHAINS_CONFIG" "$TEMP_DIR/proxychains4.conf"; then
        backup=$(mktemp "$PROXYCHAINS_CONFIG.backup.XXXXXX") || exit 1
        cp -p "$PROXYCHAINS_CONFIG" "$backup" &&
            cat "$TEMP_DIR/proxychains4.conf" > "$PROXYCHAINS_CONFIG" || exit 1
    fi
fi

# 安装 zsh
if [[ $CHOICES == *"zsh"* ]]; then
    echo "📦 检查并安装 zsh..."
    if ! command -v zsh &> /dev/null; then
        "${PKG_UPDATE[@]}" || { echo "❌ 更新包管理器失败！"; exit 1; }
        "${PKG_INSTALL[@]}" zsh || { echo "❌ 安装 zsh 失败！"; exit 1; }
    else
        echo "✅ zsh 已安装"
    fi
fi

# 安装或补全 Oh My Zsh，保留已有的插件和配置。
if [[ $CHOICES == *"oh-my-zsh"* ]]; then
    echo "✨ 安装 oh-my-zsh..."
    OMZ_DIR="$HOME/.oh-my-zsh"
    if [[ ! -f "$OMZ_DIR/oh-my-zsh.sh" ]]; then
        git clone --depth=1 https://github.com/ohmyzsh/ohmyzsh.git "$TEMP_DIR/oh-my-zsh" &&
            mkdir -p "$OMZ_DIR" &&
            cp -an "$TEMP_DIR/oh-my-zsh/." "$OMZ_DIR/" || { echo "❌ 安装 oh-my-zsh 失败！"; exit 1; }
    else
        echo "✅ oh-my-zsh 已安装"
    fi
    if [[ ! -e "$HOME/.zshrc" ]]; then
        cp "$OMZ_DIR/templates/zshrc.zsh-template" "$HOME/.zshrc" || exit 1
    fi
fi

# 安装 zsh 插件
if [[ $CHOICES == *"zsh-plugins"* ]]; then
    echo "🔌 安装 zsh 插件..."
    ZSH_CUSTOM="${ZSH_CUSTOM:-$HOME/.oh-my-zsh/custom}"
    if [ ! -d "${ZSH_CUSTOM}/plugins/zsh-autosuggestions" ]; then
        git clone https://github.com/zsh-users/zsh-autosuggestions "${ZSH_CUSTOM}/plugins/zsh-autosuggestions" || { echo "❌ 安装 zsh-autosuggestions 失败！"; exit 1; }
    fi
    if [ ! -d "${ZSH_CUSTOM}/plugins/zsh-syntax-highlighting" ]; then
        git clone https://github.com/zsh-users/zsh-syntax-highlighting.git "${ZSH_CUSTOM}/plugins/zsh-syntax-highlighting" || { echo "❌ 安装 zsh-syntax-highlighting 失败！"; exit 1; }
    fi

    # 备份并下载 .zshrc 配置
    echo "📁 备份并下载 .zshrc 配置..."
    if [ -f "$HOME/.zshrc" ]; then
        cp "$HOME/.zshrc" "$HOME/.zshrc.backup.$(date +%Y%m%d_%H%M%S)"
    fi
    ZSHRC_URL="https://raw.githubusercontent.com/Takpap/takpap.github.io/refs/heads/master/read.md"
    if curl -fsSL "$ZSHRC_URL" -o "$TEMP_DIR/zshrc"; then
        awk '
            /^[[:space:]]*source[[:space:]].*oh-my-zsh[.]sh/ && !added {
                print "plugins=(\"${(@)plugins:#command-not-found}\")"
                print "(( ${plugins[(Ie)z]} )) || plugins+=(z)"
                added = 1
            }
            { print }
            END { if (!added) exit 1 }
        ' "$TEMP_DIR/zshrc" > "$TEMP_DIR/zshrc-configured" &&
            mv "$TEMP_DIR/zshrc-configured" "$HOME/.zshrc" || {
                echo "❌ 无法在加载 Oh My Zsh 前设置插件。"
                exit 1
            }
    else
        echo "⚠️ 下载 .zshrc 失败，保留现有配置。"
    fi
fi

# 安装 Node.js
if [[ $CHOICES == *"nodejs"* ]]; then
    echo "⬇️ 安装 Node.js（n）..."
    INSTALL_NODE=0
    if ! command -v n &> /dev/null; then
        curl -fsSL https://raw.githubusercontent.com/tj/n/master/bin/n -o "$TEMP_DIR/n" || { echo "❌ 下载 n 失败！"; exit 1; }
        install -m 0755 "$TEMP_DIR/n" /usr/local/bin/n || { echo "❌ 安装 n 失败！"; exit 1; }
        INSTALL_NODE=1
    fi
    if [[ $INSTALL_NODE == 1 ]] || ! command -v node &> /dev/null || ! command -v npm &> /dev/null; then
        n lts || { echo "❌ 安装 Node.js LTS 失败！"; exit 1; }
        n latest || { echo "❌ 安装 Node.js 最新版本失败！"; exit 1; }
    else
        echo "✅ n 已安装"
    fi
    echo "🔍 验证 Node.js 安装..."
    node --version || { echo "❌ Node.js 未正确安装！"; exit 1; }
    npm --version || { echo "❌ npm 未正确安装！"; exit 1; }
fi

# 安装 Codex CLI
if [[ $CHOICES == *"codex"* ]]; then
    echo "📦 检查并安装 OpenAI Codex CLI..."
    if ! command -v codex &> /dev/null; then
        npm install -g @openai/codex || { echo "❌ 安装 Codex CLI 失败！"; exit 1; }
    fi
    codex --version || { echo "❌ Codex CLI 未正确安装！"; exit 1; }
fi

# 安装 Bun
if [[ $CHOICES == *"bun"* ]]; then
    echo "🍞 安装 Bun..."
    if ! command -v bun &> /dev/null && [[ -x "$HOME/.bun/bin/bun" ]]; then
        export PATH="$HOME/.bun/bin:$PATH"
    fi
    if ! command -v bun &> /dev/null; then
        curl -fsSL https://bun.sh/install | bash || { echo "❌ 安装 Bun 失败！"; exit 1; }
        export PATH="$HOME/.bun/bin:$PATH"
    else
        echo "✅ Bun 已安装"
    fi
    bun --version || { echo "❌ Bun 未正确安装！"; exit 1; }
fi

# .zshrc 可能刚被重新生成，已安装的 Bun 也需要恢复 PATH。
if [[ -x "$HOME/.bun/bin/bun" ]]; then
    BUN_PATH_LINE='[[ ":$PATH:" == *":$HOME/.bun/bin:"* ]] || export PATH="$HOME/.bun/bin:$PATH"'
    if ! grep -Fxq -- "$BUN_PATH_LINE" "$HOME/.zshrc" 2>/dev/null; then
        printf '\n%s\n' "$BUN_PATH_LINE" >> "$HOME/.zshrc" ||
            { echo "❌ 无法将 Bun 加入 Zsh 的 PATH！"; exit 1; }
    fi
fi

# 安装 Go
if [[ $CHOICES == *"golang"* ]]; then
    echo "📦 检查并安装 Go..."
    if ! command -v go &> /dev/null; then
        "${PKG_UPDATE[@]}" && "${PKG_INSTALL[@]}" "$GO_PACKAGE" || { echo "❌ 安装 Go 失败！"; exit 1; }
    fi
    go version || { echo "❌ Go 未正确安装！"; exit 1; }
fi

# 安装 Docker
if [[ $CHOICES == *"docker"* ]]; then
    echo "🐳 安装 Docker..."
    if ! command -v docker &> /dev/null; then
        curl -fsSL https://get.docker.com -o "$TEMP_DIR/get-docker.sh" || { echo "❌ 下载 Docker 安装脚本失败！"; exit 1; }
        sh "$TEMP_DIR/get-docker.sh" || { echo "❌ 安装 Docker 失败！"; exit 1; }
        systemctl enable docker && systemctl start docker || { echo "❌ Docker 服务启动失败！"; exit 1; }
    else
        echo "✅ Docker 已安装"
    fi
fi

# 安装 Caddy
if [[ $CHOICES == *"caddy"* ]]; then
    echo "🚀 安装 Caddy..."
    if ! command -v caddy &> /dev/null; then
        if [[ $PKG_MANAGER == apt-get ]]; then
            if ! command -v gpg &> /dev/null; then
                "${PKG_UPDATE[@]}" && "${PKG_INSTALL[@]}" gpg || exit 1
            fi
            install -d /usr/share/keyrings || exit 1
            curl -fsSL 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' -o "$TEMP_DIR/caddy.key" &&
                gpg --batch --dearmor -o "$TEMP_DIR/caddy.gpg" "$TEMP_DIR/caddy.key" &&
                install -m 0644 "$TEMP_DIR/caddy.gpg" /usr/share/keyrings/caddy-stable-archive-keyring.gpg ||
                { echo "❌ 下载或安装 Caddy GPG 密钥失败！"; exit 1; }
            curl -fsSL 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' -o "$TEMP_DIR/caddy.list" &&
                install -m 0644 "$TEMP_DIR/caddy.list" /etc/apt/sources.list.d/caddy-stable.list ||
                { echo "❌ 配置 Caddy 源失败！"; exit 1; }
        fi
        "${PKG_UPDATE[@]}" || { echo "❌ 更新包管理器失败！"; exit 1; }
        if [[ $PKG_MANAGER == dnf ]] && ! dnf -q list --available caddy &> /dev/null; then
            "${PKG_INSTALL[@]}" 'dnf-command(copr)' && dnf -y copr enable @caddy/caddy ||
                { echo "❌ 无法在当前发行版启用 Caddy 的 COPR 软件源。"; exit 1; }
        fi
        "${PKG_INSTALL[@]}" caddy || { echo "❌ 无法从已启用的软件源安装 Caddy。"; exit 1; }
        systemctl enable caddy && systemctl start caddy || { echo "❌ Caddy 服务启动失败！"; exit 1; }
    else
        echo "✅ Caddy 已安装"
    fi
fi

# 设置默认 shell 为 zsh（如果选择了 zsh）
if [[ $CHOICES == *"zsh"* ]]; then
    echo "⚙️ 设置默认 shell 为 zsh..."
    ZSH_BIN=$(command -v zsh) || exit 1
    if [[ $(getent passwd "$(id -u)" | cut -d: -f7) != "$ZSH_BIN" ]]; then
        chsh -s "$ZSH_BIN" || { echo "❌ 设置默认 shell 失败！"; exit 1; }
    fi
fi

echo "✅ 所有选择安装的组件已完成！请在新终端中运行 'zsh' 以应用配置。"
