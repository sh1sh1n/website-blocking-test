#!/usr/bin/env bash
# Одноадресная диагностика веб-сервера. Bash 3.2+, Linux / macOS.
# Все команды определены до запуска, stdin не используется для ввода данных.
set -u
export LC_ALL=C
umask 077

usage() {
  cat <<'HELP'
ip-check.sh --ip IPv4 [--domain HOST] [параметры]
  -i, --ip IPv4            обязательный адрес сервера
  -d, --domain HOST        имя сайта для DNS, SNI, сертификата и Host
  -p, --port PORT          порт HTTPS (443). При 80 проверяется только HTTP
  -n, --repeat N           число попыток (1–10, по умолчанию 3)
  -t, --timeout SEC        лимит на один запрос (1–60, по умолчанию 8)
      --path /PATH         путь GET без параметров (по умолчанию /)
      --expect-bytes N       точный размер тестового файла в байтах
      --control-domain HOST  второй HTTPS-сайт на том же IP, проверяется /
      --trace              показать краткий traceroute или mtr
  -h, --help               справка
Без --domain проверяются TCP и, если доступен OpenSSL, TLS без SNI.
При указании домена нужен curl. Запросы идут прямо на --ip, без редиректов.
Пример: bash ip-check.sh --ip 192.0.2.10 --domain example.org --repeat 3
HELP
}

die() { printf 'Ошибка: %s\n' "$*" >&2; exit 2; }
have() { command -v "$1" >/dev/null 2>&1; }
number() { [[ $1 =~ ^[1-9][0-9]{0,4}$ ]] && (( $1 <= $2 )); }
valid_ip() {
  local part
  [[ $1 =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  local IFS=.
  for part in $1; do
    [[ $part == 0 ]] || number "$part" 255 || return 1
  done
}
valid_host() {
  local label
  [[ ${#1} -le 253 && $1 =~ ^[A-Za-z0-9.-]+$ && $1 == *.* &&
     $1 != .* && $1 != *. && $1 != *..* && ${1##*.} =~ [A-Za-z] ]] || return 1
  local IFS=.
  for label in $1; do
    [[ ${#label} -le 63 && $label != -* && $label != *- ]] || return 1
  done
}

parse_args() {
  ip='' domain='' control='' port=443 attempts=3 limit=8 path=/ trace=0 expected=''
  while (( $# )); do
    case $1 in
      -h|--help) usage; exit 0 ;;
      --trace) trace=1; shift; continue ;;
      --*=*) set -- "${1%%=*}" "${1#*=}" "${@:2}"; continue ;;
      -i|--ip|-d|--domain|-p|--port|-n|--repeat|-t|--timeout|--path|--control-domain|--expect-bytes)
        (( $# >= 2 )) && [[ -n $2 && $2 != -* ]] || die "Нет значения для $1" ;;
      *) die "Неизвестный аргумент: $1. См. --help" ;;
    esac
    case $1 in
      -i|--ip) ip=$2 ;;
      -d|--domain) domain=$2 ;;
      -p|--port) port=$2 ;;
      -n|--repeat) attempts=$2 ;;
      -t|--timeout) limit=$2 ;;
      --path) path=$2 ;;
      --expect-bytes) expected=$2 ;;
      --control-domain) control=$2 ;;
    esac
    shift 2
  done
  valid_ip "$ip" || die 'Укажите --ip с IPv4, например --ip 192.0.2.10'
  number "$port" 65535 || die 'Порт должен быть от 1 до 65535'
  number "$attempts" 10 || die '--repeat должен быть от 1 до 10'
  number "$limit" 60 || die '--timeout должен быть от 1 до 60'
  [[ -z $domain ]] || valid_host "$domain" || die 'Нужно имя сайта без схемы, порта и пути. Для IDN используйте Punycode'
  [[ $path =~ ^/[A-Za-z0-9_./%~+-]*$ && $path != //* && ${#path} -le 1024 ]] || die 'Некорректный --path'
  [[ $path == / || -n $domain ]] || die '--path требует --domain'
  if [[ -n $expected ]]; then
    [[ -n $domain && $expected =~ ^[1-9][0-9]{0,7}$ ]] || die '--expect-bytes требует --domain и целое число 1–99999999'
    (( expected < limit * 1048576 )) || die 'Увеличьте --timeout или выберите файл поменьше. Лимит скорости 1 МиБ/с'
  fi
  if [[ -n $control ]]; then
    valid_host "$control" && [[ -n $domain && $port != 80 ]] || die 'Для --control-domain нужны второе имя, --domain и порт HTTPS'
    [[ $(printf %s "$domain" | tr A-Z a-z) != "$(printf %s "$control" | tr A-Z a-z)" ]] || die 'Укажите разные домены'
  fi
}

# Нужен также для macOS без GNU coreutils. Все вызовы ограничены по времени.
bounded() {
  local seconds=$1
  shift
  case $timer in
    timeout|gtimeout) "$timer" -k 1 "$seconds" "$@" ;;
    perl) perl -e 'alarm shift; exec @ARGV or exit 127' "$seconds" "$@" ;;
    *) return 127 ;;
  esac
}

auxiliary() {
  local result status records
  if [[ -n $timer ]] && have ping; then
    bounded 4 ping -n -c 2 "$ip" >/dev/null 2>&1
    status=$?
    case $status in
      0) echo 'ICMP: есть ответ' ;;
      *) echo "ICMP: нет ответа или ошибка утилиты (rc=$status)" ;;
    esac
  else
    echo 'ICMP: пропуск (нет ping или таймера)'
  fi
  if [[ -n $domain ]]; then
    if [[ -n $timer ]] && have getent; then
      result=$(bounded "$limit" getent ahostsv4 "$domain" 2>/dev/null)
      status=$?
      records=$(printf '%s\n' "$result" | awk '{print $1}')
    elif [[ -n $timer ]] && have dscacheutil; then
      result=$(bounded "$limit" dscacheutil -q host -a name "$domain" 2>/dev/null)
      status=$?
      records=$(printf '%s\n' "$result" | awk '$1=="ip_address:" {print $2}')
    else
      echo 'DNS: пропуск (нет getent/dscacheutil или таймера)'
      return
    fi
    records=$(printf '%s\n' "$records" | grep -E '^[0-9]+(\.[0-9]+){3}$' | sort -u | paste -sd, -)
    if [[ -z $records ]]; then
      echo "DNS: системный резолвер не вернул IPv4 (rc=$status). Проверяю заданный IP напрямую."
    elif [[ ,$records, == *,"$ip",* ]]; then
      echo "DNS: $records (заданный IP найден)"
    else
      echo "DNS: $records (другой IP, возможны CDN, прокси или балансировка)"
    fi
  fi
}

route_check() {
  (( trace )) || return 0
  echo 'Маршрут (лимит 20 с, звёздочки сами по себе не указывают на блокировку)'
  if [[ -z $timer ]]; then
    echo 'Пропуск: нет таймера'
  elif have traceroute; then
    bounded 20 traceroute -n -q 1 -m 18 -w 1 "$ip" 2>&1 || echo "traceroute rc=$?"
  elif have mtr; then
    bounded 20 mtr -rn -c 2 "$ip" 2>&1 || echo "mtr rc=$?"
  else
    echo 'Пропуск: нет traceroute или mtr'
  fi
}

# Для выводов используем фактический этап сбоя. curl 7 сам по себе не означает REFUSED.
failure() {
  local rc=$1 file=$2
  case $rc in
    51|60) echo CERTIFICATE; return ;;
    77) echo LOCAL_CA; return ;;
  esac
  if grep -Eqi 'Operation not permitted|Permission denied' "$file"; then
    echo PERMISSION
  elif grep -Eqi 'Connection refused' "$file"; then
    echo REFUSED
  elif grep -Eqi 'Connection reset|errno=(54|104)([^0-9]|$)' "$file"; then
    echo RESET
  elif grep -Eqi 'No route to host|Network is unreachable|Host is unreachable' "$file"; then
    echo UNREACHABLE
  elif grep -Eqi 'timed out|timeout was reached' "$file"; then
    echo TIMEOUT
  else
    case $rc in
      28|124|142) echo TIMEOUT ;;
      18) echo INCOMPLETE ;;
      35) echo TLS_ERROR ;;
      52) echo EMPTY_REPLY ;;
      56) echo RECV_ERROR ;;
      *) echo "ERROR_$rc" ;;
    esac
  fi
}

tcp_only() {
  local p=$1 rc
  if have nc; then
    bounded "$limit" nc -n -v -z -w "$limit" "$ip" "$p" >"$tmp/log" 2>&1
  else
    bounded "$limit" bash --noprofile --norc -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$ip" "$p" >"$tmp/log" 2>&1
  fi
  rc=$?
  if (( rc == 0 )); then
    echo "TCP $p: OK"
    return 0
  fi
  echo "TCP $p: $(failure "$rc" "$tmp/log") (rc=$rc)"
  return 1
}

handshake() {
  local name=$1 rc label
  local -a sni
  if [[ -n $name ]]; then
    label="TLS SNI $name"
    sni=(-servername "$name")
  else
    label="TLS без SNI"
    sni=(-noservername)
  fi
  [[ -n $timer ]] && have openssl &&
    openssl s_client -help 2>&1 | grep -q -- '-noservername' || {
      echo "$label: пропуск (нужны таймер и OpenSSL с -noservername)"
      return
    }
  bounded "$limit" openssl s_client -connect "$ip:$port" "${sni[@]}" -brief \
    -alpn http/1.1 </dev/null >"$tmp/log" 2>&1
  rc=$?
  if grep -Eq 'Protocol version: TLS' "$tmp/log" &&
     grep -Eq 'Ciphersuite: [A-Za-z0-9]' "$tmp/log"; then
    echo "$label: OK (OpenSSL, только рукопожатие, без проверки имени, rc=$rc)"
    if [[ -z $name ]]; then bare=1; fi
  else
    echo "$label: $(failure "$rc" "$tmp/log") (OpenSSL, rc=$rc)"
  fi
}

# Одна транзакция даёт все времена, даже если соединение оборвалось после HTTP 200.
# GET вместо HEAD. Тело и заголовки не публикуются. Время в секундах от старта.
web() {
  local scheme=$1 host=$2 p=$3 resource=$4 metrics rc connect app first total
  local reason detail wanted=${5:-}
  metrics=$(curl -q --silent --show-error --verbose --noproxy '*' --ipv4 --http1.1 \
    --resolve "$host:$p:$ip" --connect-timeout "$limit" --max-time "$limit" \
    --limit-rate 1M -H 'Accept-Encoding: identity' -o /dev/null \
    -w '%{http_code}|%{time_connect}|%{time_appconnect}|%{time_starttransfer}|%{size_download}|%{time_total}' \
    "$scheme://$host:$p$resource" 2>"$tmp/log")
  rc=$?
  # Не используем произвольный текст заголовков ответа для классификации ошибок.
  grep -E '^([*] |curl: )' "$tmp/log" >"$tmp/error" || :
  IFS='|' read -r code connect app first bytes total <<< "$metrics"
  tcp=0 tls=0 ok=0 stage=TCP reason=OK
  if [[ $connect == *[1-9]* || $app == *[1-9]* || $code == [1-5][0-9][0-9] ]]; then
    tcp=1
    stage=TLS
    if [[ $scheme == http || $app == *[1-9]* || $code == [1-5][0-9][0-9] ]]; then
      [[ $scheme == https ]] && tls=1
      stage=HEADERS
      if [[ $code == [2-5][0-9][0-9] ]]; then
        stage=BODY
        if (( rc == 0 )); then ok=1; stage=DONE; fi
      fi
    fi
  else
    case $rc in
      2|3|4|5|6|23|27|43|48|77) stage=LOCAL ;;
    esac
  fi
  if (( ! ok )); then
    reason=$(failure "$rc" "$tmp/error")
    if (( rc == 0 )); then reason=NO_FINAL_STATUS; fi
    case $reason in
      CERTIFICATE) stage=CERT ;;
      LOCAL_CA|PERMISSION) stage=LOCAL ;;
    esac
  fi
  if (( ok )); then
    case $code in
      3??) reason=REDIRECT ;;
      4??|5??) reason=HTTP_ERROR ;;
    esac
  fi
  if (( ok )) && [[ -n $wanted && $code == 2?? && $bytes != "$wanted" ]]; then
    ok=0 stage=BODY reason=SIZE_MISMATCH
    echo "Ожидалось $wanted байт, получено $bytes."
  fi
  printf '%s://%s:%s%s  %s/%s  HTTP=%s bytes=%s rc=%d\n' \
    "$scheme" "$host" "$p" "$resource" "$stage" "$reason" "${code:-000}" "${bytes:-0}" "$rc"
  printf '  tcp=%s tls=%s first_byte=%s total=%s s\n' \
    "${connect:--}" "${app:--}" "${first:--}" "${total:--}"
  if (( rc )); then
    detail=$(grep '^curl: ' "$tmp/log" | tail -n 1 | LC_ALL=C tr -cd '[:print:]' | cut -c1-240)
    [[ -z $detail ]] || printf '  %s\n' "$detail"
  fi
}

record_primary() {
  (( tcp_count += tcp, tls_count += tls, done_count += ok ))
  case $stage in
    LOCAL) (( local_count += 1 )) ;;
    CERT) (( cert_count += 1 )) ;;
    BODY) (( broken += 1 )); offsets="$offsets $bytes" ;;
    DONE)
      case $code in
        2??) (( good += 1 )) ;;
        3??) (( redirects += 1 )) ;;
        4??|5??) (( errors += 1 )) ;;
      esac ;;
  esac
}

summary() {
  printf '\nИтог для %s:%s, попыток %s\n' "$ip" "$port" "$attempts"
  printf 'TCP %d/%d' "$tcp_count" "$attempts"
  if [[ -z $domain ]]; then
    echo '. Для проверки конкретного сайта укажите --domain.'
    return
  fi
  (( port != 80 )) && printf ', TLS с проверкой имени %d/%d' "$tls_count" "$attempts"
  printf ', GET завершён %d/%d (2xx=%d, 3xx=%d, 4xx/5xx=%d)\n' \
    "$done_count" "$attempts" "$good" "$redirects" "$errors"
  if (( port != 80 )); then
    echo "Дополнительно: TCP 80 доступен $plain/$attempts."
    if [[ -n $control ]]; then echo "Контрольный TLS ($control): $other_tls/$attempts."; fi
  fi
  if (( local_count )); then
    echo 'Есть локальная ошибка. Проверьте разрешения, curl и хранилище CA.'
  fi
  if (( tcp_count == 0 && local_count == 0 )); then
    echo 'Нет TCP-соединения. Проверьте маршрут, доступность порта и правила firewall с обеих сторон.'
    if (( plain || other_tls || bare )); then
      echo 'Другой тест с этим IP прошёл. Полная недоступность IP не подтверждается.'
    fi
  elif (( tcp_count > 0 && tcp_count < attempts )); then
    echo 'TCP устанавливается не каждый раз. Сравните потери и журналы сервера.'
  fi
  if (( cert_count )); then
    echo 'Не прошла проверка сертификата. Проверьте имя сайта, цепочку доверия и часы клиента.'
  fi
  if (( port != 80 && tcp_count > tls_count + cert_count + local_count )); then
    echo 'Есть сбои TLS после установки TCP.'
    if (( other_tls == attempts && tls_count == 0 )); then
      echo 'TLS контрольного сайта стабилен. Проверьте настройки SNI на сервере и возможную фильтрацию по имени.'
    elif (( bare )) && [[ -z $control ]]; then
      echo 'Рукопожатие без SNI прошло. Сравните с рабочим доменом на том же IP через --control-domain.'
    fi
  fi
  if (( (port != 80 && tls_count > done_count + broken) || (port == 80 && tcp_count > done_count + broken) )); then
    echo 'Есть сбои до получения HTTP-ответа. Сверьте время с журналами веб-сервера.'
  fi
  if (( broken )); then
    echo "Ошибка передачи или неверный размер после HTTP-заголовков. Получено байт:$offsets."
    echo 'Повторите с большим таймаутом на одном статическом файле известного размера.'
  fi
  if (( errors )); then echo 'Получен HTTP 4xx/5xx. Проверьте URL, WAF, геоправила и журналы сервера.'; fi
  if (( redirects )); then echo 'Ответ 3xx. Конечный адрес не проверен.'; fi
  if (( good == attempts )); then echo 'Все GET завершились с 2xx с этой точки измерения.'; fi
}

main() {
  parse_args "$@"
  local timer='' candidate tmp
  for candidate in timeout gtimeout perl; do
    if have "$candidate"; then timer=$candidate; break; fi
  done
  if [[ -n $domain ]]; then
    have curl || die 'Установите curl для проверки сайта, даже если скрипт скачан через wget'
  elif [[ -z $timer ]]; then
    die 'Для TCP нужен timeout, gtimeout или perl'
  fi
  tmp=$(mktemp -d /tmp/ip-check.XXXXXXXX) || die 'Не удалось создать временный каталог'
  trap 'rm -rf -- "$tmp"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM HUP
  local tcp_count=0 tls_count=0 cert_count=0 local_count=0 done_count=0 broken=0 offsets=''
  local good=0 redirects=0 errors=0 plain=0 other_tls=0 bare=0 attempt
  local tcp tls ok stage code bytes
  printf '=== %s | IP=%s | port=%s | domain=%s | timeout=%ss ===\n' \
    "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$ip" "$port" "${domain:-none}" "$limit"
  if [[ -n $domain ]]; then echo 'HTTP/1.1, GET до 1 МиБ/с. Время в секундах от старта запроса.'; fi
  auxiliary
  for ((attempt=1; attempt<=attempts; attempt++)); do
    printf '\n[%d/%d] %s UTC\n' "$attempt" "$attempts" "$(date -u '+%H:%M:%S')"
    if [[ -z $domain ]]; then
      if tcp_only "$port"; then (( tcp_count += 1 )); fi
      if (( port != 80 )); then tcp_only 80; fi
    elif (( port == 80 )); then
      web http "$domain" 80 "$path" "$expected"
      record_primary
    else
      web https "$domain" "$port" "$path" "$expected"
      record_primary
      if [[ -n $control ]]; then
        web https "$control" "$port" /
        (( other_tls += tls ))
      fi
      web http "$domain" 80 /
      (( plain += tcp ))
    fi
    if (( attempt < attempts )); then sleep 1; fi
  done
  if (( port != 80 )); then
    if [[ -n $domain ]]; then handshake "$domain"; fi
    handshake ''
  fi
  route_check
  summary
  echo 'Одна точка измерения не определяет, кто ограничивает доступ. Сравните с другой сетью и логами сервера.'
  if [[ -z $domain ]]; then
    (( tcp_count == attempts )) && exit 0
  else
    if [[ -n $expected ]]; then
      (( good == attempts )) && exit 0
    else
      (( done_count == attempts && errors == 0 )) && exit 0
    fi
  fi
  exit 1
}

main "$@" </dev/null
