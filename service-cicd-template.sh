#!/usr/bin/env bash
#
# Bootstrap: структура cicd (как в шаблоне), подмодуль cicd/k8s, Dockerfile'ы,
# CODEOWNERS, GitLab MR template, cicd-env.yml.
# Идемпотентен: повторный запуск не перезаписывает существующие файлы (см. --force).
#
# Запуск через `sh …` игнорирует shebang — нужен именно bash (pipefail и т.д.).
if [ -z "${BASH_VERSION:-}" ]; then
  exec /usr/bin/env bash "$0" "$@"
fi

set -euo pipefail

readonly SUBMODULE_URL='ssh://git@gitlab-vv.vkusvill.ru:10022/bur-arch/microservices-team/cicd-template.git'
readonly SUBMODULE_PATH='cicd/k8s'

# --- цвета ---
readonly C_INFO='\033[0;36m'
readonly C_OK='\033[0;32m'
readonly C_WARN='\033[1;33m'
readonly C_ERR='\033[0;31m'
readonly C_DIM='\033[0;90m'
readonly C_RESET='\033[0m'

log_info() { echo -e "${C_INFO}[INFO]${C_RESET} $*"; }
log_ok()   { echo -e "${C_OK}[ OK ]${C_RESET} $*"; }
log_warn() { echo -e "${C_WARN}[WARN]${C_RESET} $*"; }
log_err()  { echo -e "${C_ERR}[ERR ]${C_RESET} $*" >&2; }

usage() {
  cat <<EOF
Создаёт структуру CI/CD (cicd/, подмодуль k8s, Dockerfile'ы, GitLab, CODEOWNERS).

Использование: $(basename "$0") [опции] [ЦЕЛЕВОЙ_КАТАЛОГ]

Опции:
  -h, --help          Справка
  -n, --dry-run       Только вывести, что было бы сделано
  -f, --force         Перезаписать все целевые файлы, в т.ч. без маркера и env с секретами
  -y, --yes           Не спрашивать подтверждение целевой директории

ЦЕЛЕВОЙ_КАТАЛОГ — корень репозитория (если не указан — см. переменную PATH_FOLDER
в cicd-env.yml или текущая директория).

Скрипт на bash. Вызов `sh service-cicd-template.sh` тоже работает: при не-bash идёт
перезапуск через /usr/bin/env bash. Предпочтительно: `bash …` или `chmod +x` и `./…`.

PATH_FOLDER задаёт каталог генерации файлов по умолчанию (см. cicd-env.yml).

Переменные cicd задаются в cicd-env.yml (в т.ч. PATH_FOLDER, app_name, …).
Файлы с маркером шаблона (${MARKER} или для MR — HTML-комментарий сервиса шаблона)
при каждом запуске пересобираются из актуального cicd-env.yml.

Чтобы перестать синхронизировать файл, удалите маркер из этого файла.

env.prod.yaml / env.test.yaml создаются один раз (там секреты); не перезаписываются
без --force.

После настройки: в репозиторий GitLab добавьте учётную запись Jenkins с ролью Maintainer.

Существующие Dockerfile / Dockerfile.base перед записью шаблона сохраняются как
old_Dockerfile и old_Dockerfile.base (если имя уже занято — добавляется метка времени).
Если файл без маркера шаблона и без --force, переименование не выполняется — как и перезапись.
EOF
}

DRY_RUN=0
FORCE=0
ASSUME_YES=0
CLI_TARGET=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    -n|--dry-run) DRY_RUN=1; shift ;;
    -f|--force) FORCE=1; shift ;;
    -y|--yes) ASSUME_YES=1; shift ;;
    -*)
      log_err "Неизвестная опция: $1"
      usage
      exit 2
      ;;
    *)
      if [[ -n "${CLI_TARGET}" ]]; then
        log_err "Указано больше одного целевого каталога"
        exit 2
      fi
      CLI_TARGET="$1"
      shift
      ;;
  esac
done

TARGET_ROOT=""
# Если корень целевого проекта задан через PATH_FOLDER в cicd-env.yml из другого каталога —
# здесь путь к тому файлу; шаблоны читают переменные из него, а не из ${TARGET_ROOT}/cicd-env.yml.
INVOCATION_ENV_FILE=""
MARKER='# created by service-cicd-template.sh'
MARKER_HTML='<!-- created by service-cicd-template.sh -->'

file_has_template_marker() {
  local path="$1"
  [[ -f "$path" ]] || return 1
  grep -qF "${MARKER}" "$path" 2>/dev/null || grep -qF "${MARKER_HTML}" "$path" 2>/dev/null
}

# Простое чтение плоского YAML key: value (одна строка на ключ, без вложенности).
get_env_val() {
  local key="$1"
  local file="$2"
  [[ -f "$file" ]] || { echo ''; return 0; }
  local line
  line="$(grep -E "^[[:space:]]*${key}:" "$file" | head -1)" || true
  if [[ -z "$line" ]]; then
    echo ''
    return 0
  fi
  local val
  val="${line#*:}"
  val="${val#"${val%%[![:space:]]*}"}"
  # снять кавычки
  if [[ "$val" =~ ^\".*\"$ ]]; then
    val="${val:1:${#val}-2}"
  elif [[ "$val" =~ ^\'.*\'$ ]]; then
    val="${val:1:${#val}-2}"
  fi
  echo "$val"
}

get_path_folder_from_file() {
  local f="$1"
  local pf
  pf="$(get_env_val PATH_FOLDER "$f")"
  if [[ -z "$pf" ]]; then
    pf="$(get_env_val path_folder "$f")"
  fi
  printf '%s' "$pf"
}

# Задаёт глобальную TARGET_ROOT. Без CLI-аргумента: из ./cicd-env.yml (PATH_FOLDER) или текущий каталог.
# Если PATH_FOLDER ведёт в другой каталог, подстановки для шаблонов читаются из того же cicd-env.yml
# (см. INVOCATION_ENV_FILE), а не из cicd-env.yml в целевом проекте.
resolve_target_root() {
  INVOCATION_ENV_FILE=""
  local cli="$1"
  local cwd
  cwd="$(pwd -L)"

  if [[ -n "$cli" ]]; then
    TARGET_ROOT="$(cd "$cli" && pwd)"
    return 0
  fi

  local env_file="${cwd}/cicd-env.yml"
  if [[ -f "$env_file" ]]; then
    local pf
    pf="$(get_path_folder_from_file "$env_file")"
    pf="${pf:-.}"
    pf="${pf%/}" # без завершающего /
    if [[ -z "$pf" ]] || [[ "$pf" == "." ]] || [[ "$pf" == "./" ]]; then
      TARGET_ROOT="$cwd"
      return 0
    fi
    local resolved_cwd
    resolved_cwd="$(cd "$cwd" && pwd)"
    # Абсолютный путь (в т.ч. /c/... в Git Bash)
    if [[ "$pf" == /* ]] || [[ "$pf" =~ ^[A-Za-z]:[\\/] ]]; then
      TARGET_ROOT="$(cd "$pf" && pwd)"
    else
      TARGET_ROOT="$(cd "${cwd}/${pf}" && pwd)"
    fi
    if [[ "$TARGET_ROOT" != "$resolved_cwd" ]]; then
      INVOCATION_ENV_FILE="$env_file"
    fi
    return 0
  fi

  TARGET_ROOT="$cwd"
}

confirm_target_directory() {
  [[ "$DRY_RUN" -eq 1 ]] && return 0
  [[ "$ASSUME_YES" -eq 1 ]] && return 0

  echo -e "${C_WARN}Будут созданы/обновлены файлы CI/CD в каталоге:${C_RESET}"
  echo -e "  ${C_INFO}${TARGET_ROOT}${C_RESET}"
  echo ""

  if [[ ! -t 0 ]]; then
    log_err "Неинтерактивный ввод (stdin не TTY). Запустите с опцией --yes или в обычном терминале."
    exit 1
  fi

  local reply
  read -r -p "Продолжить именно с этим каталогом? [y/N] " reply || true
  if [[ ! "$reply" =~ ^[Yy]$ ]] && [[ ! "$reply" =~ ^[Yy][Ee][Ss]$ ]]; then
    log_info "Отменено."
    exit 0
  fi
}

# Та же схема полей, что в шаблоне cicd-env.yml в корне этого репозитория (пустые значения для нового сервиса).
template_bootstrap_cicd_env() {
  cat << 'ENVEOF'
# Переменные для шаблонов CI/CD (service-cicd-template.sh подставляет их в cicd/*.yaml и Dockerfile).
# Формат: простой YAML, одна пара ключ: значение на строку.

# Целевая директория проекта для генерации cicd/, Dockerfile и т.д.: «.» — папка, где лежит cicd-env.yml (по умолчанию).
PATH_FOLDER: .

app_name:
app_team:
service:
system:
# Путь образа в Harbor без registry (сегмент после harbor/...).
git_repo_url:
ENVEOF
}

ensure_cicd_env() {
  if [[ -f "${CICD_ENV_TARGET}" ]]; then
    log_info "Уже есть: ${CICD_ENV_TARGET}"
    return 0
  fi
  if [[ "$DRY_RUN" -eq 1 ]]; then
    log_info "[dry-run] создал бы ${CICD_ENV_TARGET}"
    return 0
  fi
  template_bootstrap_cicd_env > "${CICD_ENV_TARGET}"
  log_ok "Создан ${CICD_ENV_TARGET} (заполните значения)"
}

# Режим managed (по умолчанию): если файл уже есть и содержит MARKER — перезаписать
# из шаблона (актуализация после правок cicd-env.yml). Без маркера — не трогать.
# Режим once: только создать при отсутствии файла (env с секретами и т.п.).
write_file() {
  local path="$1"
  local content="$2"
  local mode="${3:-managed}"

  if [[ "$DRY_RUN" -eq 1 ]]; then
    log_info "[dry-run] записал бы: $path"
    return 0
  fi

  mkdir -p "$(dirname "$path")"

  if [[ "$FORCE" -eq 1 ]]; then
    printf '%s\n' "$content" > "$path"
    log_ok "Записан (--force): $path"
    return 0
  fi

  if [[ ! -e "$path" ]]; then
    printf '%s\n' "$content" > "$path"
    log_ok "Записан: $path"
    return 0
  fi

  if [[ "$mode" == "once" ]]; then
    log_info "Пропуск (уже есть, секреты не перезаписываются): $path"
    return 0
  fi

  if file_has_template_marker "$path"; then
    printf '%s\n' "$content" > "$path"
    log_ok "Обновлён из cicd-env.yml: $path"
    return 0
  fi

  log_info "Пропуск (файл без маркера шаблона — не перезаписываем): $path"
}

# Перезапишется ли Dockerfile/Dockerfile.base шаблоном (та же логика, что у write_file в режиме managed).
docker_template_will_overwrite() {
  local path="$1"
  [[ "$FORCE" -eq 1 ]] && return 0
  [[ ! -e "$path" ]] && return 0
  file_has_template_marker "$path" && return 0
  return 1
}

# Если Dockerfile уже есть и будет заменён шаблоном — сохранить как old_<имя> в том же каталоге.
rename_existing_docker_to_old_prefix() {
  local path="$1"
  [[ -f "$path" ]] || return 0
  docker_template_will_overwrite "$path" || return 0

  local dir base dest
  dir="$(dirname "$path")"
  base="$(basename "$path")"
  dest="${dir}/old_${base}"

  if [[ "$DRY_RUN" -eq 1 ]]; then
    log_info "[dry-run] переименовал бы $path → $dest"
    return 0
  fi

  if [[ -e "$dest" ]]; then
    local stamp
    stamp="$(date +%Y%m%d%H%M%S)"
    log_warn "$(basename "$dest") уже есть — сохраняю как ${dest}.${stamp}"
    mv "$dest" "${dest}.${stamp}"
  fi

  mv "$path" "$dest"
  log_ok "Резервная копия Docker: $(basename "$path") → $(basename "$dest")"
}

template_schema_deploy() {
  local app_name app_team service system git_repo_url
  app_name="$(get_env_val app_name "${CICD_ENV}")"
  app_team="$(get_env_val app_team "${CICD_ENV}")"
  service="$(get_env_val service "${CICD_ENV}")"
  system="$(get_env_val system "${CICD_ENV}")"
  git_repo_url="$(get_env_val git_repo_url "${CICD_ENV}")"
  [[ -n "$app_name" ]] || app_name='CHANGE_ME_APP'
  [[ -n "$app_team" ]] || app_team='CHANGE_ME_TEAM'
  [[ -n "$service" ]] || service="$app_name"
  [[ -n "$system" ]] || system='CHANGE_ME_SYSTEM'
  [[ -n "$git_repo_url" ]] || git_repo_url='CHANGE_ME_GROUP/CHANGE_ME_REPO'

  cat <<EOF
---

global:
  app_name: ${app_name}
  app_team: ${app_team}
  git_repo_url: ${git_repo_url}
  arch:
    service: ${service}
    system: ${system}

import:
- ./vars/common.yaml
- ./vars/env.{{env_name.removesuffix('-canary')}}.yaml

include:
- name: deploy
  include_file: 'deploy/app.yaml'
${MARKER}
...
EOF
}

template_common_yaml() {
  local git_repo_url
  git_repo_url="$(get_env_val git_repo_url "${CICD_ENV}")"
  [[ -n "$git_repo_url" ]] || git_repo_url='CHANGE_ME_GROUP/CHANGE_ME_REPO'

  cat <<EOF
---

k8s:
  name_prefix: "{{env_name}}-env-"
  name_postfix: ""
  canary_weight: "{{canary_weight | default('0')}}"

env:
  APP_IMAGE_BASE: {{docker_registry | default('harbor.kube01.vkusvill.ru')}}/${git_repo_url}
  IMAGE_TAG: "{{image_tag}}"
  SWARM_RESTARTPOLICY_WINDOW: {{1 if env_name == 'prod' else 120}}s
  ENV: {{env_name}}
  APP_CONF_PATH: "/app_confs/app_conf.yaml"
  INGRESS_DNS_HTTP: {{'http.local' if env_name == 'local' else ('%s-%s.svc.vkusvill.ru' % (app_name, env_name.removesuffix('-canary'))).replace('-prod', '').replace('-k8s', '')}}
  HTTP_PORT: 8000
${MARKER}
...
EOF
}

template_env_prod() {
  cat <<EOF
---
meta:
  imports_output_result: k8s

k8s:
  mem_requests_mi: 100
  mem_limits_mi: 1024
  cpu_requests_m: 10
  cpu_limits_m: 500
  replicas: 1

env:
  POSTGRES_HOST: CHANGE_ME_HOST
  POSTGRES_PORT: 5432
  POSTGRES_USER: CHANGE_ME_USER
  POSTGRES_PASSWORD: {{utils.vault('REPLACE_WITH_VAULT_CIPHER')}}
  POSTGRES_DB: CHANGE_ME_DB
  POSTGRES_SCHEMA: public
${MARKER}
EOF
}

template_env_test() {
  cat <<EOF
---
meta:
  imports_output_result: k8s

k8s:
  mem_requests_mi: 512
  mem_limits_mi: 3072
  cpu_requests_m: 250
  cpu_limits_m: 3000
  replicas: 1

env:
  POSTGRES_HOST: CHANGE_ME_HOST
  POSTGRES_PORT: 5432
  POSTGRES_USER: CHANGE_ME_USER
  POSTGRES_PASSWORD: CHANGE_ME_PASSWORD
  POSTGRES_DB: CHANGE_ME_DB
  POSTGRES_SCHEMA: public
${MARKER}
EOF
}

template_deploy_app() {
  cat <<'EOF'
---

include:
  - name: api
    path: k8s/k8s
    values:
      command: ["uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8000"]
      metrics:
        enable: false
      services:
        port_http: "{{env.HTTP_PORT}}"
      ingresses:
        host_http: "{{env.INGRESS_DNS_HTTP}}"
      replicas: "{{k8s.replicas}}"
      resources:
        mem_requests_mi: "{{k8s.mem_requests_mi}}"
        mem_limits_mi: "{{k8s.mem_limits_mi}}"
        cpu_requests_m: "{{k8s.cpu_requests_m}}"
        cpu_limits_m: "{{k8s.cpu_limits_m}}"
# created by service-cicd-template.sh
EOF
}

template_dockerfile_base() {
  cat <<'EOF'
ARG DOCKER_REGISTRY="harbor.kube01.vkusvill.ru"
FROM ${DOCKER_REGISTRY}/hub.docker.com/python:3.12-slim-bookworm

ENV PYTHONUNBUFFERED=1
ENV PYTHONDONTWRITEBYTECODE=1
ENV PIP_NO_CACHE_DIR=1
ENV TZ Europe/Moscow

WORKDIR /app
# created by service-cicd-template.sh
EOF
}

template_dockerfile() {
  local git_repo_url
  git_repo_url="$(get_env_val git_repo_url "${CICD_ENV}")"
  [[ -n "$git_repo_url" ]] || git_repo_url='CHANGE_ME_GROUP/CHANGE_ME_REPO'

  cat <<EOF
#-----------------------------------------------------------------------------
# base
ARG DOCKER_REGISTRY="harbor.kube01.vkusvill.ru"
FROM \${DOCKER_REGISTRY}/${git_repo_url}:base AS base

WORKDIR /app
ENV PYTHONPATH=/app

#-----------------------------------------------------------------------------
# depends

FROM base as depends
ARG CI_GIT_URL=gitlab-vv.vkusvill.ru
ARG CI_GIT_USER=jenkins
ARG CI_GIT_TOKEN
ARG CI_CACHE_PROXY=https://nexus.int.vkusvill.ru/repository/pypi-group/simple/
RUN echo "machine \${CI_GIT_URL} login \${CI_GIT_USER} password \${CI_GIT_TOKEN}" > ~/.netrc && chmod 600 ~/.netrc
COPY requirements.txt requirements.txt
RUN PIP_ARGS=\$(if [ -n "\${CI_CACHE_PROXY}" ]; then echo "--index-url \${CI_CACHE_PROXY} --trusted-host nexus.int.vkusvill.ru"; fi) && \\
    pip install --no-cache-dir \$PIP_ARGS -r requirements.txt

#-----------------------------------------------------------------------------
# lint

FROM depends as lint
COPY . .
RUN run flake8

#-----------------------------------------------------------------------------
# test

FROM depends as test
COPY . .
RUN coverage run --source=src/ -m pytest \\
    --junit-xml=report-test.xml \\
    --continue-on-collection-errors || true
RUN coverage xml -o report-test-coverage.xml; poetry run coverage report | tee report-test-coverage.txt

#-----------------------------------------------------------------------------
# app — подстройте COPY под структуру своего сервиса

FROM depends as app
RUN rm -rf /root/.cache/pip && \\
    rm -rf /root/.cache/pypoetry

COPY app/ ./app/

EXPOSE 8000

ENTRYPOINT ["python"]
# created by service-cicd-template.sh
EOF
}

template_codeowners() {
  cat <<'EOF'
[CICD] @team-cicd
/cicd/docker-swarm/
/cicd/k8s/
/cicd/deploy/
/cicd/schema-deploy.yaml
/cicd/vars/common.yaml
/cicd-env.yml
/Dockerfile
/Dockerfile.base
/CODEOWNERS
# created by service-cicd-template.sh
EOF
}

template_mr_default() {
  cat <<'EOF'
**Тикет:** XXX

**Описание:** XXX

**Затронутые методы/консольные команды:** XXX

**Затронутый путь пользователя:** XXX

**Аффект на внешние сервисы:** XXX

**Новые методы:** XXX

**План отката:**

Стандартное флоу реверта:
1. [Сделать реверт коммита в гитлаб](https://bookstack.int.vkusvill.ru/books/cicd/page/gitlab-revert-kommita)
2. [Запустить деплой ревертнутого коммита через Jenkins](https://bookstack.int.vkusvill.ru/books/cicd/page/reliz-projekta-cerez-jenkins)

В случае вопросов - писать в телеграм [Алексею Попову](https://t.me/vellindan)

**Что сделать перед релизом:**

1. Смержить мердж реквест в main
2. [Запустить деплой через Jenkins](https://bookstack.int.vkusvill.ru/books/cicd/page/reliz-projekta-cerez-jenkins)
3. [Ссылка на deploy в Jenkins](https://jenkins.int.vkusvill.ru/view/neuroanalysis/job/deploy-neuroanalysis-prod/)

[Подробности по заполнению](https://bookstack.int.vkusvill.ru/books/reliznaia-politika/page/obshhie-pravila-oformleniia-merdz-rekvestov-dlia-proda)

<!-- created by service-cicd-template.sh -->
EOF
}

ensure_dir() {
  local d="$1"
  if [[ "$DRY_RUN" -eq 1 ]]; then
    log_info "[dry-run] mkdir -p $d"
    return 0
  fi
  mkdir -p "$d"
  log_ok "Каталог: $d"
}

try_git_submodule() {
  if [[ "$DRY_RUN" -eq 1 ]]; then
    log_info "[dry-run] проверка подмодуля ${SUBMODULE_PATH}"
    return 0
  fi

  if ! git -C "${TARGET_ROOT}" rev-parse --is-inside-work-tree &>/dev/null; then
    log_warn "Не git-репозиторий — подмодуль ${SUBMODULE_PATH} пропущен (инициализируйте git и запустите снова)."
    return 0
  fi

  if [[ -f "${TARGET_ROOT}/.gitmodules" ]] && grep -qF "[submodule \"${SUBMODULE_PATH}\"]" "${TARGET_ROOT}/.gitmodules" 2>/dev/null; then
    log_info "Подмодуль уже в .gitmodules: ${SUBMODULE_PATH}"
    if [[ -d "${TARGET_ROOT}/${SUBMODULE_PATH}" ]]; then
      log_info "Подтянуть обновления: git submodule update --init --recursive"
    fi
    return 0
  fi

  if [[ -e "${TARGET_ROOT}/${SUBMODULE_PATH}" ]]; then
    if [[ -f "${TARGET_ROOT}/${SUBMODULE_PATH}/.git" ]] || [[ -d "${TARGET_ROOT}/${SUBMODULE_PATH}/.git" ]]; then
      log_warn "${SUBMODULE_PATH} уже существует, но не зарегистрирован в .gitmodules. Добавьте вручную или удалите каталог и повторите."
      return 0
    fi
    log_err "Каталог ${SUBMODULE_PATH} существует и не является клоном подмодуля. Удалите/переименуйте его и запустите снова."
    return 1
  fi

  log_info "Добавление подмодуля: ${SUBMODULE_URL} -> ${SUBMODULE_PATH}"
  if ! git -C "${TARGET_ROOT}" submodule add "${SUBMODULE_URL}" "${SUBMODULE_PATH}"; then
    log_err "git submodule add завершился с ошибкой."
    return 1
  fi
  log_ok "Подмодуль добавлен: ${SUBMODULE_PATH}"
}

main() {
  resolve_target_root "${CLI_TARGET}"
  readonly TARGET_ROOT
  CICD_ENV_TARGET="${TARGET_ROOT}/cicd-env.yml"
  if [[ -n "${INVOCATION_ENV_FILE:-}" ]] && [[ -f "${INVOCATION_ENV_FILE}" ]]; then
    CICD_ENV="${INVOCATION_ENV_FILE}"
  else
    CICD_ENV="${CICD_ENV_TARGET}"
  fi

  confirm_target_directory

  log_info "Корень целевого проекта: ${TARGET_ROOT}"
  if [[ "${CICD_ENV}" != "${CICD_ENV_TARGET}" ]]; then
    log_info "Переменные для шаблонов (app_name, …): ${CICD_ENV}"
  fi

  ensure_dir "${TARGET_ROOT}/cicd"
  ensure_dir "${TARGET_ROOT}/cicd/deploy"
  ensure_dir "${TARGET_ROOT}/cicd/vars"
  ensure_dir "${TARGET_ROOT}/.gitlab/merge_request_templates"

  ensure_cicd_env

  # После ensure_cicd_env файл может быть только что создан — читаем подстановки
  write_file "${TARGET_ROOT}/cicd/schema-deploy.yaml" "$(template_schema_deploy)"
  write_file "${TARGET_ROOT}/cicd/deploy/app.yaml" "$(template_deploy_app)"
  write_file "${TARGET_ROOT}/cicd/vars/common.yaml" "$(template_common_yaml)"
  write_file "${TARGET_ROOT}/cicd/vars/env.prod.yaml" "$(template_env_prod)" once
  write_file "${TARGET_ROOT}/cicd/vars/env.test.yaml" "$(template_env_test)" once

  rename_existing_docker_to_old_prefix "${TARGET_ROOT}/Dockerfile.base"
  write_file "${TARGET_ROOT}/Dockerfile.base" "$(template_dockerfile_base)"

  rename_existing_docker_to_old_prefix "${TARGET_ROOT}/Dockerfile"
  write_file "${TARGET_ROOT}/Dockerfile" "$(template_dockerfile)"

  write_file "${TARGET_ROOT}/CODEOWNERS" "$(template_codeowners)"
  write_file "${TARGET_ROOT}/.gitlab/merge_request_templates/.default.md" "$(template_mr_default)"

  try_git_submodule || {
    log_err "Сбой при настройке подмодуля."
    exit 1
  }

  log_ok "Готово."
  echo -e "${C_DIM}Подсказка: после правок cicd-env.yml снова запустите скрипт — файлы с маркером обновятся. Секреты в env.* трогайте вручную или используйте --force.${C_RESET}"
  echo -e "${C_INFO}В репозиторий GitLab добавьте учётную запись Jenkins с ролью Maintainer (для CI/сабмодулей/токенов).${C_RESET}"
}

main "$@"
