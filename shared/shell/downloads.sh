# Shared, hash-checked resume support for macOS plugin packages.

hash_ok() {
    local file="$1" expected="$2" actual
    [[ -f "$file" ]] || return 1
    actual="$(/usr/bin/shasum -a 256 "$file")"
    [[ "${actual%% *}" == "$expected" ]]
}

download() {
    local address="$1" digest="$2" target="$3" timeout="${4:-600}" alternate="${5:-}"
    local partial="$download_dir/$digest.part" url response
    if hash_ok "$target" "$digest"; then return 0; fi
    if hash_ok "$partial" "$digest"; then
        /bin/mv -f -- "$partial" "$target"
        return
    fi
    for url in "$address" "${alternate:-$address}"; do
        printf '正在下载或续传 %s…\n' "${target##*/}"
        if response=$(/usr/bin/curl --fail --location --show-error --progress-bar \
                --continue-at - --connect-timeout 20 --max-time "$timeout" \
                --speed-time 60 --speed-limit 512 --proto '=https' --tlsv1.2 \
                --write-out '%{http_code}' "$url" -o "$partial"); then
            printf '正在校验下载文件 %s…\n' "${target##*/}"
            if hash_ok "$partial" "$digest"; then
                /bin/mv -f -- "$partial" "$target"
                return
            fi
            rm -f -- "$partial"
            echo '下载校验未通过，将尝试其他可用下载地址。'
        elif [[ "$response" == "416" ]]; then
            rm -f -- "$partial"
        fi
    done
    printf '暂时无法下载 %s，重新运行安装可继续。\n' "${target##*/}"
    return 1
}

