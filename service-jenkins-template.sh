#!/usr/bin/env bash
#
# Генерация Jenkins job YAML (каталог PATH_FOLDER_JENKINS/system/service + файлы по образцу dwh-alert-manager).
# Переменные: cicd-env.yml — PATH_FOLDER_JENKINS, service, system, git_repo_url
# (+ PATH_FOLDER целевого проекта как у service-cicd-template.sh).
#
# Запуск через `sh …` игнорирует shebang — нужен bash.
if [ -z "${BASH_VERSION:-}" ]; then
  exec /usr/bin/env bash "$0" "$@"
fi

set -euo pipefail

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

readonly MARKER='# created by service-jenkins-template.sh'

usage() {
  cat <<EOF
Генерирует каталог Jenkins jobs (как dwh-alert-manager/) из cicd-env.yml.

Использование: $(basename "$0") [опции] [ЦЕЛЕВОЙ_КАТАЛОГ]

Подстановки из cicd-env.yml:
  PATH_FOLDER_JENKINS — базовый каталог; yaml = PATH_FOLDER_JENKINS/system/service/
  service       — папка и суффикс имён файлов (вместо dwh-alert-manager)
  system        — значение folder в {% set folder = ... %}
  git_repo_url  — значение project_path в {% set project_path = ... %}
  project_git_uuid — один новый UUID во всех файлах, где он задаётся

Путь PATH_FOLDER_JENKINS: абсолютный или относительный к текущей директории запуска
(как PATH_FOLDER). «.» — текущий каталог (pwd).

Опции:
  -h, --help          Справка
  -n, --dry-run       Только показать действия
  -f, --force         Перезаписать файлы с маркером шаблона (и без маркера — все)

ЦЕЛЕВОЙ_КАТАЛОГ — корень репозитория (или PATH_FOLDER из cicd-env.yml в текущей папке).

Пример cicd-env.yml см. рядом с service-cicd-template.sh.
EOF
}

DRY_RUN=0
FORCE=0
CLI_TARGET=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    -n|--dry-run) DRY_RUN=1; shift ;;
    -f|--force) FORCE=1; shift ;;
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
INVOCATION_ENV_FILE=""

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
    pf="${pf%/}"
    if [[ -z "$pf" ]] || [[ "$pf" == "." ]] || [[ "$pf" == "./" ]]; then
      TARGET_ROOT="$cwd"
      return 0
    fi
    local resolved_cwd
    resolved_cwd="$(cd "$cwd" && pwd)"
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

# Экранирование для {% set x = "..." %} в Jinja (двойные кавычки).
escape_jinja_dq() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  printf '%s' "$s"
}

# Разрешить каталог из значения YAML (абсолютный путь или относительный к cwd).
# Несуществующие компоненты не создаём; при наличии realpath -m — канонический путь без mkdir.
resolve_env_directory() {
  local pf="$1"
  local cwd
  cwd="$(pwd -L)"
  pf="${pf%/}"
  if [[ -z "$pf" ]] || [[ "$pf" == "." ]] || [[ "$pf" == "./" ]]; then
    printf '%s\n' "$(cd "$cwd" && pwd)"
    return 0
  fi
  local target
  if [[ "$pf" == /* ]] || [[ "$pf" =~ ^[A-Za-z]:[\\/] ]]; then
    target="$pf"
  else
    target="${cwd}/${pf}"
  fi
  if command -v realpath >/dev/null 2>&1; then
    realpath -m "$target"
    return 0
  fi
  mkdir -p "$target"
  cd "$target" && pwd
}

gen_uuid() {
  local u
  if command -v uuidgen >/dev/null 2>&1; then
    u="$(uuidgen)"
  elif [[ -r /proc/sys/kernel/random/uuid ]]; then
    u="$(cat /proc/sys/kernel/random/uuid)"
  elif command -v python3 >/dev/null 2>&1; then
    u="$(python3 -c 'import uuid; print(uuid.uuid4())')"
  else
    log_err "Нужен uuidgen, python3 или /proc/sys/kernel/random/uuid для UUID."
    exit 1
  fi
  printf '%s' "$(printf '%s' "$u" | tr '[:upper:]' '[:lower:]')"
}

file_has_marker() {
  local path="$1"
  [[ -f "$path" ]] || return 1
  grep -qF "${MARKER}" "$path" 2>/dev/null
}

write_generated_file() {
  local path="$1"
  local content="$2"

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

  if file_has_marker "$path"; then
    printf '%s\n' "$content" > "$path"
    log_ok "Обновлён из cicd-env.yml: $path"
    return 0
  fi

  log_info "Пропуск (нет маркера шаблона — не перезаписываем): $path"
}

tpl_update_env_board() {
  local folder pname
  folder="$(escape_jinja_dq "$SYSTEM")"
  pname="$(escape_jinja_dq "$SERVICE")"
  cat <<EOF
{% extends "../../_common_templates/update-env-board-py.yaml.tmpl" %}

{% set folder = "${folder}" %}
{% set project_name = "${pname}" %}
{% set envs = [ 'test', 'prod'] %}
${MARKER}
EOF
}

tpl_migrate_db_prod() {
  local folder path uuid_q
  folder="$(escape_jinja_dq "$SYSTEM")"
  path="$(escape_jinja_dq "$GIT_REPO")"
  uuid_q="$(escape_jinja_dq "$GIT_UUID")"
  cat <<EOF
{% extends "../../_common_templates/migrate-db-alembic.yaml.tmpl" %}

{% set folder = "${folder}" %}
{% set project_path = "${path}" %}
{% set project_envs = ['prod'] %}

{% block job_properties %}
{{super()}}
    {% set allow_build_users =
      users.team_releasers_infra
      + users.team_cicd
      + users.team_sre
      + ['USER:a.shugalov_automacon.ru']
    %}
    {% include "../../_common_templates/limit-access-for-build.yaml.tmpl" %}
{% endblock %}

{% set project_git_uuid = "${uuid_q}" %}
${MARKER}
EOF
}

tpl_migrate_db_test() {
  local folder path uuid_q
  folder="$(escape_jinja_dq "$SYSTEM")"
  path="$(escape_jinja_dq "$GIT_REPO")"
  uuid_q="$(escape_jinja_dq "$GIT_UUID")"
  cat <<EOF
{% extends "../../_common_templates/migrate-db-alembic.yaml.tmpl" %}

{% set folder = "${folder}" %}
{% set project_path = "${path}" %}
{% set project_envs = ['test'] %}

{% set project_git_uuid = "${uuid_q}" %}
${MARKER}
EOF
}

tpl_deploy_prod() {
  local folder path uuid_q
  folder="$(escape_jinja_dq "$SYSTEM")"
  path="$(escape_jinja_dq "$GIT_REPO")"
  uuid_q="$(escape_jinja_dq "$GIT_UUID")"
  cat <<EOF
{% extends "../../_common_templates/deploy.yaml.tmpl" %}

{% set folder = "${folder}" %}
{% set project_path = "${path}" %}
{% set project_envs = ['prod'] %}
{% set disable_docker_image_branch = true %}
{% set docker_registry = docker_reg_harbor %}

{% set enable_run_migrations = true %}
{% set command_migrations_up = 'upgrade head' %}

{% set parameter_gitref_type = 'revision' %}
{% set parameter_gitref_branch_filter = 'origin/main' %}

{% block job_properties %}
{{super()}}
    {% set allow_build_users =
      users.team_releasers_infra
      + users.team_cicd
      + users.team_sre
      + ['USER:a.shugalov_automacon.ru']
    %}
    {% include "../../_common_templates/limit-access-for-build.yaml.tmpl" %}
{% endblock %}

#TODO TMP
{% set project_git_uuid = "${uuid_q}" %}
${MARKER}
EOF
}

tpl_deploy_test() {
  local folder path uuid_q
  folder="$(escape_jinja_dq "$SYSTEM")"
  path="$(escape_jinja_dq "$GIT_REPO")"
  uuid_q="$(escape_jinja_dq "$GIT_UUID")"
  cat <<EOF
{% extends "../../_common_templates/deploy.yaml.tmpl" %}

{% set folder = "${folder}" %}
{% set project_path = "${path}" %}
{% set project_envs = ['test'] %}

{% set disable_docker_image_branch = true %}
{% set docker_registry = docker_reg_harbor %}

{% set enable_run_migrations = true %}
{% set command_migrations_up = 'upgrade head' %}

#TODO TMP
{% set project_git_uuid = "${uuid_q}" %}
${MARKER}
EOF
}

tpl_build() {
  local folder path
  folder="$(escape_jinja_dq "$SYSTEM")"
  path="$(escape_jinja_dq "$GIT_REPO")"
  cat <<EOF
{% extends "../../_common_templates/build.yaml.tmpl" %}

{% set folder = "${folder}" %}
{% set project_path = "${path}" %}
{% set enable_dind_external = true %}
{% set run_stage_trivy_image_in_external_job = true %}
{% set docker_registry = docker_reg_harbor %}
{% set disable_docker_image_branch = true %}

{% import_vars './_quality-gates.yaml' %}
${MARKER}
EOF
}

tpl_control_env_test() {
  local folder path
  folder="$(escape_jinja_dq "$SYSTEM")"
  path="$(escape_jinja_dq "$GIT_REPO")"
  cat <<EOF
{% extends "../../_common_templates/control-env.yaml.tmpl" %}

{% set folder = "${folder}" %}
{% set project_path = "${path}" %}
{% set project_envs = ['test'] %}
${MARKER}
EOF
}

tpl_control_env_prod() {
  local folder path
  folder="$(escape_jinja_dq "$SYSTEM")"
  path="$(escape_jinja_dq "$GIT_REPO")"
  cat <<EOF
{% extends "../../_common_templates/control-env.yaml.tmpl" %}

{% set folder = "${folder}" %}
{% set project_path = "${path}" %}
{% set project_envs = ['prod'] %}

{% block job_properties %}
{{super()}}
    {% set allow_build_users =
      users.team_releasers_infra
      + users.team_cicd
      + users.team_sre
      + ['USER:a.shugalov_automacon.ru']
    %}
    {% include "../../_common_templates/limit-access-for-build.yaml.tmpl" %}
{% endblock %}
${MARKER}
EOF
}

tpl_check_env_hosts() {
  local folder path
  folder="$(escape_jinja_dq "$SYSTEM")"
  path="$(escape_jinja_dq "$GIT_REPO")"
  cat <<EOF
{% extends "../../_common_templates/check-env-hosts.yaml.tmpl" %}

{% set folder = "${folder}" %}
{% set project_path = "${path}" %}
${MARKER}
EOF
}

tpl_cleanup_docker_registry() {
  local folder path
  folder="$(escape_jinja_dq "$SYSTEM")"
  path="$(escape_jinja_dq "$GIT_REPO")"
  cat <<EOF
{% extends "../../_common_templates/cleanup-docker-registry.yaml.tmpl" %}

{% set folder = "${folder}" %}
{% set project_path = "${path}" %}
{% set docker_registry = docker_reg_harbor %}
${MARKER}
EOF
}

tpl_scan_trivy() {
  local folder path
  folder="$(escape_jinja_dq "$SYSTEM")"
  path="$(escape_jinja_dq "$GIT_REPO")"
  cat <<EOF
{% extends "../../_common_templates/scan-trivy-image.yaml.tmpl" %}

{% set folder = "${folder}" %}
{% set project_path = "${path}" %}
{% set enable_dind_external = true %}
${MARKER}
EOF
}

tpl_showlog() {
  local folder path
  folder="$(escape_jinja_dq "$SYSTEM")"
  path="$(escape_jinja_dq "$GIT_REPO")"
  cat <<EOF
{% extends "../../_common_templates/showlog.yaml.tmpl" %}

{% set folder = "${folder}" %}
{% set project_path = "${path}" %}
{% set services = ['app'] %}
${MARKER}
EOF
}

tpl_encrypt_conf_string() {
  local folder path
  folder="$(escape_jinja_dq "$SYSTEM")"
  path="$(escape_jinja_dq "$GIT_REPO")"
  cat <<EOF
{% extends "../../_common_templates/encrypt-conf-string-k11y.yaml.tmpl" %}

{% set folder = "${folder}" %}
{% set project_path = "${path}" %}
${MARKER}
EOF
}

tpl_quality_gates() {
  cat <<EOF
{% set ignore_stage_verify_commit = true %}
{% set ignore_stage_check_common_libs = true %}
{% set ignore_stage_trivy_depends = true %}
{% set trivy_depends_severity = "CRITICAL" %}
{% set ignore_stage_semgrep = true %}
{% set ignore_stage_gitleaks = true %}
{% set ignore_stage_lint = true %}
{% set ignore_stage_test = true %}
{% set ignore_stage_test_coverage = true %}
{% set test_coverage_metric = "METHOD" %}
{% set test_coverage_threshold = 65.0 %}
{% set ignore_stage_trivy_image = true %}
{% set trivy_image_severity = "CRITICAL" %}
${MARKER}
EOF
}

tpl_build_docker_base() {
  local folder path
  folder="$(escape_jinja_dq "$SYSTEM")"
  path="$(escape_jinja_dq "$GIT_REPO")"
  cat <<EOF
{% extends "../../_common_templates/build-docker-base.yaml.tmpl" %}

{% set folder = "${folder}" %}
{% set project_path = "${path}" %}
{% set docker_registry = docker_reg_harbor %}
${MARKER}
EOF
}

tpl_validate() {
  local folder path
  folder="$(escape_jinja_dq "$SYSTEM")"
  path="$(escape_jinja_dq "$GIT_REPO")"
  cat <<EOF
{% extends "../../_common_templates/validate.yaml.tmpl" %}

{% set folder = "${folder}" %}
{% set project_path = "${path}" %}
${MARKER}
EOF
}

main() {
  resolve_target_root "${CLI_TARGET}"
  readonly TARGET_ROOT

  local CICD_ENV_TARGET="${TARGET_ROOT}/cicd-env.yml"
  local CICD_ENV
  if [[ -n "${INVOCATION_ENV_FILE:-}" ]] && [[ -f "${INVOCATION_ENV_FILE}" ]]; then
    CICD_ENV="${INVOCATION_ENV_FILE}"
  else
    CICD_ENV="${CICD_ENV_TARGET}"
  fi

  if [[ ! -f "$CICD_ENV" ]]; then
    log_err "Не найден cicd-env.yml (ожидался: ${CICD_ENV})"
    exit 1
  fi

  SERVICE="$(get_env_val service "$CICD_ENV")"
  SYSTEM="$(get_env_val system "$CICD_ENV")"
  GIT_REPO="$(get_env_val git_repo_url "$CICD_ENV")"

  if [[ -z "$SERVICE" ]]; then
    log_err "В cicd-env.yml нужно задать service:"
    exit 1
  fi
  if [[ -z "$SYSTEM" ]]; then
    log_err "В cicd-env.yml нужно задать system (folder в шаблонах Jenkins):"
    exit 1
  fi
  if [[ -z "$GIT_REPO" ]]; then
    log_err "В cicd-env.yml нужно задать git_repo_url (project_path):"
    exit 1
  fi

  local jenkins_base
  jenkins_base="$(get_env_val PATH_FOLDER_JENKINS "$CICD_ENV")"
  if [[ -z "$jenkins_base" ]]; then
    log_err "В cicd-env.yml задайте PATH_FOLDER_JENKINS — базовый каталог; задания: PATH_FOLDER_JENKINS/system/service/"
    exit 1
  fi

  GIT_UUID="$(gen_uuid)"

  local jenkins_root out
  jenkins_root="$(resolve_env_directory "$jenkins_base")"
  out="${jenkins_root}/${SYSTEM}/${SERVICE}"

  log_info "Корень проекта (репозиторий): ${TARGET_ROOT}"
  log_info "PATH_FOLDER_JENKINS → ${jenkins_root}; каталог Jenkins jobs: ${out}"
  log_info "folder (system): ${SYSTEM}  project_path (git_repo_url): ${GIT_REPO}"
  log_info "project_git_uuid (одинаковый): ${GIT_UUID}"
  if [[ "${CICD_ENV}" != "${CICD_ENV_TARGET}" ]]; then
    log_info "Переменные из: ${CICD_ENV}"
  fi

  if [[ "$DRY_RUN" -eq 1 ]]; then
    log_info "[dry-run] mkdir -p ${out}"
  else
    mkdir -p "${out}"
  fi

  write_generated_file "${out}/update-env-board-${SERVICE}.yaml" "$(tpl_update_env_board)"
  write_generated_file "${out}/migrate-db-${SERVICE}-prod.yaml" "$(tpl_migrate_db_prod)"
  write_generated_file "${out}/migrate-db-${SERVICE}..yaml" "$(tpl_migrate_db_test)"
  write_generated_file "${out}/deploy-${SERVICE}-prod.yaml" "$(tpl_deploy_prod)"
  write_generated_file "${out}/deploy-${SERVICE}.yaml" "$(tpl_deploy_test)"
  write_generated_file "${out}/build-${SERVICE}.yaml" "$(tpl_build)"
  write_generated_file "${out}/control-env-${SERVICE}.yaml" "$(tpl_control_env_test)"
  write_generated_file "${out}/control-env-${SERVICE}-prod.yaml" "$(tpl_control_env_prod)"
  write_generated_file "${out}/check-env-hosts-${SERVICE}.yaml" "$(tpl_check_env_hosts)"
  write_generated_file "${out}/cleanup-docker-registry-${SERVICE}.yaml" "$(tpl_cleanup_docker_registry)"
  write_generated_file "${out}/scan-trivy-image-${SERVICE}.yaml" "$(tpl_scan_trivy)"
  write_generated_file "${out}/showlog-${SERVICE}.yaml" "$(tpl_showlog)"
  write_generated_file "${out}/encrypt-conf-string-${SERVICE}.yaml" "$(tpl_encrypt_conf_string)"
  write_generated_file "${out}/_quality-gates.yaml" "$(tpl_quality_gates)"
  write_generated_file "${out}/build-docker-base-${SERVICE}.yaml" "$(tpl_build_docker_base)"
  write_generated_file "${out}/validate-${SERVICE}.yaml" "$(tpl_validate)"

  log_ok "Готово."
  echo -e "${C_DIM}Повторный запуск обновляет файлы с маркером «${MARKER}»; остальные не трогает без --force.${C_RESET}"
}

main "$@"
