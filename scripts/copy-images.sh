#!/usr/bin/env bash
set -euo pipefail

image_list=${1:-images.txt}
declare -a images=() platforms=() namespaces=()
declare -A first_namespace=() duplicate_images=()
line_number=0

# 报告清单中格式错误的行，在登录和推送前退出。
invalid_line() {
    printf '%s:%s：格式错误，应为镜像引用或 --platform=系统/架构[/变体] 镜像引用\n' \
        "$image_list" "$line_number" >&2
    exit 1
}

while IFS= read -r line || [[ -n $line ]]; do
    line_number=$((line_number + 1))
    read -r -a fields <<< "${line%$'\r'}"
    if (( ${#fields[@]} == 0 )) || [[ ${fields[0]} == \#* ]]; then
        continue
    fi

    platform=''
    case ${fields[0]} in
        --platform=*)
            (( ${#fields[@]} == 2 )) || invalid_line
            platform=${fields[0]#--platform=}
            ;;
        --platform)
            (( ${#fields[@]} == 3 )) || invalid_line
            platform=${fields[1]}
            ;;
        *)
            (( ${#fields[@]} == 1 )) || invalid_line
            ;;
    esac
    if [[ ${fields[0]} == --platform* && ! $platform =~ ^[a-z0-9_-]+/[a-z0-9_-]+(/[a-z0-9_-]+)?$ ]]; then
        invalid_line
    fi

    image=${fields[${#fields[@]}-1]}
    ref_without_digest=${image%%@*}
    image_name_tag=${ref_without_digest##*/}
    image_name=${image_name_tag%%:*}
    [[ -n $image_name && $image != -* ]] || invalid_line

    # 保留旧规则：两段取第一段，三段取第二段，其他情况不加命名空间前缀。
    IFS=/ read -r -a path_parts <<< "$ref_without_digest"
    namespace=''
    case ${#path_parts[@]} in
        2) namespace=${path_parts[0]} ;;
        3) namespace=${path_parts[1]} ;;
    esac
    if [[ ! ${first_namespace[$image_name]+exists} ]]; then
        first_namespace[$image_name]=$namespace
    elif [[ ${first_namespace[$image_name]} != "$namespace" ]]; then
        duplicate_images[$image_name]=true
    fi

    images+=("$image")
    platforms+=("$platform")
    namespaces+=("$namespace")
done < "$image_list"

(( ${#images[@]} > 0 )) || exit 0
: "${ALIYUN_REGISTRY:?缺少阿里云仓库地址}" "${ALIYUN_NAME_SPACE:?缺少阿里云命名空间}"
: "${ALIYUN_REGISTRY_USER:?缺少阿里云用户名}" "${ALIYUN_REGISTRY_PASSWORD:?缺少阿里云密码}"
printf '%s\n' "$ALIYUN_REGISTRY_PASSWORD" |
    skopeo login --username "$ALIYUN_REGISTRY_USER" --password-stdin "$ALIYUN_REGISTRY"

for i in "${!images[@]}"; do
    image=${images[i]}
    platform=${platforms[i]}
    namespace=${namespaces[i]}
    ref_without_digest=${image%%@*}
    image_name_tag=${ref_without_digest##*/}
    image_name=${image_name_tag%%:*}

    source_image=$image
    if [[ $image == *@* && $image_name_tag == *:* ]]; then
        # Skopeo 的仓库引用不能同时含标签和摘要；从源引用去掉标签，目标仍用原标签。
        source_image="${ref_without_digest%:*}@${image#*@}"
    fi
    if [[ $image_name_tag != *:* ]]; then
        image_name_tag+=:latest
    fi

    platform_prefix=''
    platform_args=()
    if [[ -n $platform ]]; then
        IFS=/ read -r os arch variant <<< "$platform"
        platform_prefix="${platform//\//_}_"
        platform_args=(--override-os "$os" --override-arch "$arch")
        if [[ -n $variant ]]; then
            platform_args+=(--override-variant "$variant")
        fi
    fi
    namespace_prefix=''
    if [[ -n $namespace && ${duplicate_images[$image_name]+exists} ]]; then
        namespace_prefix="${namespace}_"
    fi

    target_image="$ALIYUN_REGISTRY/$ALIYUN_NAME_SPACE/$platform_prefix$namespace_prefix$image_name_tag"
    printf '转存 %s -> %s\n' "$image" "$target_image"
    skopeo "${platform_args[@]}" copy "docker://$source_image" "docker://$target_image"
done
