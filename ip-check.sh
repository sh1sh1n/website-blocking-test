#!/usr/bin/env bash
# ip-check 2.1. Диагностика доступности своего сайта. Bash 3.2+, Linux / macOS.
# Все команды определены до запуска, stdin не используется для ввода данных.
set -u
export LC_ALL=C
umask 077

usage() {
  cat <<'HELP'
ip-check 2.1
  --ip IP                           TCP и TLS без SNI
  --domain HOST                     проверка адресов из DNS (по умолчанию IPv4)
  --ip IP   --domain HOST           только указанный IP, с SNI и Host
  --ip IP   --domain HOST --compare указанный IP и адреса из DNS
  -4, --ipv4              только IPv4
  -6, --ipv6              только IPv6 (нужен Python 3)
      --both              сравнить IPv4 и IPv6 сайта
      --ask               спросить домен или IP в терминале
  -i и -d — короткие варианты --ip и --domain
  -v, --verbose            детали curl, профиль передачи и тесты OpenSSL
      --rkn                домен через сторонний rkn-test.ru (без ключа)
      --rkn-seyka          явные --ip и/или --domain через платный API Сейки
                           (переменная SEYKA_API_KEY). Для API нужен Python 3.
      --https-only         без проверки порта 80
      --http2              предложить HTTP/2, показать согласованную версию
  -p, --port PORT          порт HTTPS (443). При 80 проверяется только HTTP
  -n, --repeat N           число попыток (1–10, по умолчанию 3)
  -t, --timeout SEC        лимит на один запрос (1–60, по умолчанию 8)
      --path /PATH         путь GET без параметров (по умолчанию /)
      --expect-bytes N       точный размер тестового файла в байтах
      --control-domain HOST  второй HTTPS-сайт на том же IP, проверяется /
      --trace              показать краткий traceroute или mtr
  -h, --help               справка
С доменом дополнительные проверки OpenSSL включаются через --verbose.
Для сайта нужен curl. До 8 адресов из DNS на семейство, без перехода по редиректам.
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

# IPv6 из разных источников приводим к одной записи для удаления повторов.
normalize_v6() {
  local v=$1
  if [[ $v == \[*\] ]]; then v=${v:1:${#v}-2}; fi
  [[ $v == *:* && $v =~ ^[A-Fa-f0-9:.]+$ ]] || return 1
  python3 -I -c 'import sys,ipaddress
try:
    a=ipaddress.IPv6Address(sys.argv[1])
    if a.ipv4_mapped is not None: sys.exit(1)
    print(a)
except ValueError:
    sys.exit(1)' "$v"
}

# stdin занят текстом скрипта при запуске из curl. Ответ читается только с tty.
ask_site() {
  local value host
  if ! { : </dev/tty; } 2>/dev/null; then die 'Нет терминала. Пример запуска: bash ip-check.sh --domain example.org'; fi
  if [[ $family == both ]]; then
    echo 'Сравнение IPv4 и IPv6 · Введите имя сайта или вставьте ссылку.'
  else
    echo 'Проверка сайта · Введите домен или вставьте ссылку. Можно также ввести IP.'
  fi
  while :; do
    printf 'Адрес (например, example.org) > '
    read -r value </dev/tty || exit 2
    [[ -n $value ]] || exit 2
    case $value in
      [Hh][Tt][Tt][Pp][Ss]://*|[Hh][Tt][Tt][Pp]://*) value=${value#*://} ;;
      *://*) echo 'Нужна ссылка на сайт с http или https.'; continue ;;
    esac
    host=${value%%[/?#]*}
    if [[ $family == both ]] && ! valid_host "$host"; then
      echo 'Для сравнения IPv4 и IPv6 нужно имя сайта, например example.org.'
      continue
    fi
    if valid_ip "$host"; then ip=$host
    elif [[ $host == *:* ]] && have python3 && ip=$(normalize_v6 "$host"); then :
    elif valid_host "$host"; then domain=$host
    else
      echo 'Проверьте адрес. Введите только имя сайта без порта или IP. Для IPv6 нужен Python 3.'
      continue
    fi
    if [[ -n $domain ]]; then
      echo "Проверяю главную страницу https://$domain/ из этой сети. Путь и параметры ссылки пропускаю."
    else
      echo "Проверяю соединение с $ip на портах 443 и 80."
    fi
    return
  done
}

parse_args() {
  family='' ask=0 ip='' domain='' control='' port=443 attempts=3 limit=8 path=/ trace=0 expected='' registry='' verbose=0 compare=0 https_only=0 proto=--http1.1
  if (( $# == 0 )) && [[ -t 1 ]]; then ask=1; fi
  while (( $# )); do
    case $1 in
      -h|--help) usage; exit 0 ;;
      --rkn|--rkn-seyka)
        [[ -z $registry ]] || die 'Выберите один источник реестра'
        registry=$1; shift; continue ;;
      -4|--ipv4|-6|--ipv6|--both)
        [[ -z $family ]] || die 'Укажите один режим из -4, -6 или --both'
        case $1 in -4|--ipv4) family=4 ;; -6|--ipv6) family=6 ;; *) family=both ;; esac
        shift; continue ;;
      --ask) ask=1; shift; continue ;;
      -v|--verbose) verbose=1; shift; continue ;;
      --compare) compare=1; shift; continue ;;
      --https-only) https_only=1; shift; continue ;;
      --http2) proto=--http2; shift; continue ;;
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
  if (( ask )); then
    [[ -z $domain && -z $ip ]] || die '--ask используется без --domain и --ip'
    ask_site
  fi
  [[ -n $domain || -n $ip ]] || die 'Укажите --domain или --ip'
  if (( compare )) && [[ -z $domain || -z $ip ]]; then die '--compare требует --ip и --domain'; fi
  if [[ $proto == --http2 && ( -z $domain || $port == 80 ) ]]; then die '--http2 требует домен и порт HTTPS'; fi
  if (( https_only )) && [[ $port == 80 ]]; then die '--https-only несовместим с --port 80'; fi
  if [[ -z $family ]]; then
    if [[ $ip == *:* ]]; then family=6; else family=4; fi
  fi
  if [[ $family == both && ( -z $domain || ( -n $ip && $compare != 1 ) ) ]]; then
    die '--both требует домен. Если указан IP, добавьте --compare'
  fi
  if [[ $family != 4 ]] && ! have python3; then die 'Для IPv6 нужен Python 3'; fi
  if [[ $ip == *:* ]]; then
    [[ $family != 4 ]] || die 'IPv6 несовместим с -4'
    ip=$(normalize_v6 "$ip") || die 'Некорректный IPv6. Введите адрес без порта и зоны интерфейса'
  elif [[ -n $ip ]]; then
    valid_ip "$ip" || die 'Некорректный IPv4'
    [[ $family != 6 ]] || die 'IPv4 несовместим с -6'
  fi
  if [[ $registry == --rkn && -z $domain ]]; then die '--rkn требует домен. Для IP есть --rkn-seyka'; fi
  if [[ -n $registry ]]; then
    have python3 && have curl || die 'Для запросов к реестру нужны Python 3 и curl'
  fi
  if [[ $registry == --rkn-seyka ]]; then
    [[ $api_key =~ ^[A-Za-z0-9._~+/=-]+$ ]] || die 'Нужен корректный SEYKA_API_KEY'
  fi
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
    [[ -n $ip ]] || die 'Укажите --ip, на котором размещён контрольный сайт'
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

ping_check() {
  local status
  if [[ -z $timer ]]; then echo 'ICMP: нет таймера'; return; fi
  if [[ $af == 6 ]] && have ping6; then
    bounded 4 ping6 -n -c 2 "$ip" >/dev/null 2>&1
  elif have ping; then
    if [[ $af == 6 ]]; then bounded 4 ping -6 -n -c 2 "$ip" >/dev/null 2>&1
    else bounded 4 ping -n -c 2 "$ip" >/dev/null 2>&1; fi
  else echo 'ICMP: нет ping'; return; fi
  status=$?
  if (( status == 0 )); then ping_ok=1; fi
  if (( ping_ok )); then echo 'ICMP: есть ответ'
  else echo "ICMP: нет ответа или ошибка утилиты (rc=$status)"; fi
}

# Снимок системного резолвера один раз за запуск. Сохраняем порядок ответа.
resolve_site() {
  local kind=$1 result status candidate raw records='' rr=A
  [[ $kind == 6 ]] && rr=AAAA
  if [[ -z $timer ]]; then
    echo 'DNS: нет timeout, gtimeout или Perl'
    return 2
  elif [[ $kind == 6 ]]; then
    raw=$(bounded "$limit" python3 -I -c 'import ipaddress,socket,sys
try:
    for r in socket.getaddrinfo(sys.argv[1],None,socket.AF_INET6,socket.SOCK_STREAM):
        a=ipaddress.IPv6Address(r[4][0])
        if a.ipv4_mapped is None and not r[4][3]: print(a)
except socket.gaierror as e:
    if e.errno in (socket.EAI_NONAME,getattr(socket,"EAI_NODATA",None),getattr(socket,"EAI_ADDRFAMILY",None)): sys.exit(0)
    sys.exit(1)' "$domain" 2>/dev/null)
    status=$?
  elif have getent; then
    result=$(bounded "$limit" getent ahostsv4 "$domain" 2>/dev/null)
    status=$?
    raw=$(printf '%s\n' "$result" | awk '{print $1}')
  elif have dscacheutil; then
    result=$(bounded "$limit" dscacheutil -q host -a name "$domain" 2>/dev/null)
    status=$?
    raw=$(printf '%s\n' "$result" | awk '$1=="ip_address:" {print $2}')
  elif have python3; then
    raw=$(bounded "$limit" python3 -I -c 'import socket,sys
for r in socket.getaddrinfo(sys.argv[1], None, socket.AF_INET, socket.SOCK_STREAM):
    print(r[4][0])' "$domain" 2>/dev/null)
    status=$?
  else
    echo 'DNS: нужен getent, dscacheutil или Python 3'
    return 2
  fi
  if (( status == 2 )) && [[ $kind == 4 && -z $raw ]]; then
    echo "DNS: нет IPv4 ($rr) в ответе системного резолвера"
    return 3
  fi
  if (( status != 0 )); then echo "DNS IPv$kind: ошибка системного резолвера (rc=$status)"; return 1; fi
  while IFS= read -r candidate; do
    if [[ $kind == 4 ]]; then valid_ip "$candidate" || continue
    else [[ $candidate == *:* && $candidate =~ ^[a-f0-9:]+$ ]] || continue; fi
    [[ " $records " == *" $candidate "* ]] && continue
    records="${records:+$records }$candidate"
  done <<< "$raw"
  if [[ -z $records ]]; then echo "DNS: нет IPv$kind ($rr) в ответе системного резолвера"; return 3; fi
  printf 'DNS IPv%s: %s' "$kind" "$records"
  if [[ -n $direct && ( ( $kind == 6 && $direct == *:* ) || ( $kind == 4 && $direct != *:* ) ) ]]; then
    if [[ " $records " == *" $direct "* ]]; then
      printf ' (заданный IP найден)'
    else
      printf ' (указанный IP отсутствует в ответе)'
    fi
  fi
  printf '\n'
  all_records="${all_records:+$all_records }$records"
}

resolve_targets() {
  local kind rc result=0
  for kind in 4 6; do
    [[ $family == both || $family == "$kind" ]] || continue
    rc=0
    resolve_site "$kind" || rc=$?
    if (( rc == 2 )); then result=2
    elif (( rc == 1 && ! result )); then result=1; fi
  done
  if [[ -z $all_records && $result == 0 ]]; then result=1; fi
  return "$result"
}

route_check() {
  (( trace )) || return 0
  echo 'Маршрут (лимит 20 с, звёздочки сами по себе не указывают на блокировку)'
  if [[ -z $timer ]]; then
    echo 'Пропуск: нет таймера'
  elif [[ $af == 6 ]] && have traceroute6; then
    bounded 20 traceroute6 -n -q 1 -m 18 -w 1 "$ip" 2>&1 || echo "traceroute6 rc=$?"
  elif [[ $af == 6 ]] && have traceroute; then
    bounded 20 traceroute -6 -n -q 1 -m 18 -w 1 "$ip" 2>&1 || echo "traceroute rc=$?"
  elif have traceroute; then
    bounded 20 traceroute -n -q 1 -m 18 -w 1 "$ip" 2>&1 || echo "traceroute rc=$?"
  elif have mtr; then
    bounded 20 mtr "-$af" -rn -c 2 "$ip" 2>&1 || echo "mtr rc=$?"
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
  elif grep -Eqi 'No route to host|Network is unreachable|Host is unreachable|Network unreachable|Cannot assign requested address|Address family not supported' "$file"; then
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
  if [[ $af == 6 ]] && have nc; then
    bounded "$limit" nc -6 -n -v -z -w "$limit" "$ip" "$p" >"$tmp/log" 2>&1
  elif have nc; then
    bounded "$limit" nc -n -v -z -w "$limit" "$ip" "$p" >"$tmp/log" 2>&1
  else
    bounded "$limit" bash --noprofile --norc -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$ip" "$p" >"$tmp/log" 2>&1
  fi
  rc=$?
  if (( rc == 0 )); then
    tcp_result=OK
    if (( verbose )); then echo "TCP $p: OK"; fi
    return 0
  fi
  tcp_result=$(failure "$rc" "$tmp/log")
  if (( verbose )); then echo "TCP $p: $tcp_result (rc=$rc)"; fi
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
  bounded "$limit" openssl s_client -connect "$endpoint:$port" "${sni[@]}" -brief \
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

# Читаем поток без сохранения страницы. Замеры относятся к получению данных curl.
# Метрики curl идут отдельно в stderr, поэтому тело не может подменить их.
observe() {
  python3 -I -c '
import os, time
first = last = None
total = 0
points = {}
while True:
    data = os.read(0, 65536)
    now = time.monotonic()
    if not data:
        break
    if first is None:
        first = now
    last = now
    total += len(data)
    points[int(now-first)] = total
if first is None:
    print("0|0|0|0|-")
else:
    profile = " ".join("+%ds=%d" % p for p in sorted(points.items()))
    print("%d|%.2f|%.2f|%d|%s" % (total, last-first, now-last, now-last >= 3, profile))
'
}

# Печатаем только выбранные поля финального ответа. Исключаем управляющие символы.
headers() {
  awk '
    /^HTTP\// {delete values; next}
    {
      key=tolower($1)
      if (key ~ /^(content-length|content-encoding|cf-ray|cf-cache-status|transfer-encoding):$/) {
        sub(/^[^:]+:[ \t]*/, "")
        gsub(/[^A-Za-z0-9._,: +\/-]/, "")
        values[key]=substr($0,1,80)
      }
    }
    END {
      n=split("content-length: content-encoding: transfer-encoding: cf-ray: cf-cache-status:", fields, " ")
      for(i=1;i<=n;i++) if (fields[i] in values) printf "  %s %s",fields[i],values[fields[i]]
    }' "$tmp/headers"
}

web() {
  local scheme=$1 host=$2 p=$3 resource=$4 metrics rc connect app first total actual
  local reason detail wanted=${5:-} protocol=$proto size active idle paused profile hdr
  local fmt='%{http_code}|%{time_connect}|%{time_appconnect}|%{time_starttransfer}|%{size_download}|%{time_total}|%{http_version}'
  local -a request status
  [[ $scheme == http ]] && protocol=--http1.1
  request=(curl -q --silent --show-error --verbose --noproxy '*' "--ipv$af" "$protocol"
    --resolve "$host:$p:$endpoint" --connect-timeout "$connect_limit" --max-time "$limit"
    --limit-rate 1M -H 'Accept-Encoding: identity' -D "$tmp/headers" "$scheme://$host:$p$resource")
  : >"$tmp/headers"
  stalled=0
  if (( observer )); then
    "${request[@]}" --no-buffer -o - -w "%{stderr}\nIPCHECK=$fmt\n" 2>"$tmp/log" | observe >"$tmp/profile"
    status=("${PIPESTATUS[@]}")
    rc=${status[0]}
    metrics=$(sed -n 's/^IPCHECK=//p' "$tmp/log" | tail -n 1)
    if (( status[1] != 0 )); then echo 'Локальная ошибка при измерении потока.'; rc=23; fi
  else
    metrics=$("${request[@]}" -o /dev/null -w "$fmt" 2>"$tmp/log")
    rc=$?
  fi
  # Не используем произвольный текст заголовков ответа для классификации ошибок.
  grep -E '^([*] |curl: )' "$tmp/log" >"$tmp/error" || :
  IFS='|' read -r code connect app first bytes total actual <<< "$metrics"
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
  if (( rc == 23 )) || [[ -z $metrics && $reason != PERMISSION ]]; then stage=LOCAL; reason=MEASUREMENT; ok=0; fi
  if (( ok )); then
    case $code in
      3??) reason=REDIRECT ;;
      4??|5??) reason=HTTP_ERROR ;;
    esac
  fi
  if (( ok )) && [[ -n $wanted && $code == 2?? && $bytes != "$wanted" ]]; then
    ok=0 stage=BODY reason=SIZE_MISMATCH
    if (( verbose )); then echo "Ожидалось $wanted байт, получено $bytes."; fi
  fi
  hdr=''
  if [[ -n $actual && $actual != 0 ]]; then hdr=$(headers); fi
  active='' idle='' profile=''
  if (( observer && rc == 28 )) && [[ $stage == BODY ]]; then
    IFS='|' read -r size active idle paused profile < "$tmp/profile"
    if [[ -n $size && $size == "$bytes" && $size != 0 ]]; then
      stalled=$paused
    else
      idle=''
    fi
  fi

  if (( $# == 5 )); then
    if [[ $hdr == *"cf-ray: "* ]]; then (( ray_count += 1 )); fi
    if [[ -n $hdr && $hdr != "$last_headers" ]]; then
      printf '%s\n' "$hdr" >>"$tmp/selected"
      last_headers=$hdr
    fi
  fi
  last_reason=$reason
  if (( ! verbose )); then
    if (( $# == 5 )); then
      # Только основной GET. Пятый аргумент может быть пустым.
      row "$connect" "$app" "$first" "$total" "$actual" "$reason" "$idle"
    else
      if [[ $scheme == http ]]; then
        plain_status="$plain_status ${code:-000}"
      fi
    fi
    return 0
  fi

  printf '%s://%s:%s%s  %s/%s  HTTP=%s bytes=%s rc=%d\n' \
    "$scheme" "$host" "$p" "$resource" "$stage" "$reason" "${code:-000}" "${bytes:-0}" "$rc"
  printf '  tcp=%s tls=%s first_byte=%s total=%s s\n' \
    "${connect:--}" "${app:--}" "${first:--}" "${total:--}"
  if [[ -n $actual && $actual != 0 ]]; then printf '  HTTP/%s%s\n' "$actual" "$hdr"; fi
  if [[ -n $idle ]]; then
    printf '  От первого до последнего блока %s с, затем без данных %s с.\n' "$active" "$idle"
    printf '  Байт по секундам от начала тела: %s\n' "$profile"
  fi
  if (( rc )); then
    detail=$(grep '^curl: ' "$tmp/log" | tail -n 1 | LC_ALL=C tr -cd '[:print:]' | cut -c1-240)
    [[ -z $detail ]] || printf '  %s\n' "$detail"
  fi
}

row() {
  local txt color=$red version=$5 reason=$6 idle=$7 status=${code:-000}
  [[ $status != 000 ]] || status=-
  [[ $version != 0 && -n $version ]] || version=-
  case $stage/$reason in
    DONE/OK) txt='OK'; color=$green ;;
    DONE/REDIRECT) txt='Редирект'; color=$yellow ;;
    DONE/HTTP_ERROR) txt='Ошибка HTTP' ;;
    TCP/TIMEOUT) txt='Таймаут TCP' ;;
    TCP/UNREACHABLE) txt="Нет маршрута IPv$af" ;;
    TCP/REFUSED) txt='Отказ TCP' ;;
    TLS/TIMEOUT) txt='Таймаут TLS' ;;
    HEADERS/TIMEOUT) txt='Таймаут до HTTP' ;;
    CERT/*) txt='Ошибка сертификата' ;;
    BODY/TIMEOUT)
      txt='Таймаут загрузки'
      if [[ -n $idle ]]; then txt="$txt · без данных $idle с"; fi ;;
    BODY/SIZE_MISMATCH) txt="Ожидалось $expected байт" ;;
    BODY/INCOMPLETE) txt='Неполная загрузка' ;;
    LOCAL/PERMISSION) txt='Нет разрешения у клиента' ;;
    *) txt="$stage/$reason" ;;
  esac
  awk -v n="$attempt" -v ver="$version" -v code="$status" -v c="$1" -v a="$2" -v f="$3" -v t="$4" -v b="${bytes:-0}" '
    function ms(x) {return x>0?sprintf("%.0f",1000*x):"-"}
    BEGIN {
      printf "%3d %5s %5s %6s %6s %7s %7s %10s  ", n,ver,code,ms(c),ms(a-c),ms(f),ms(t),b
    }'
  printf '%s%s%s\n' "$color" "$txt" "$reset"
}

record_primary() {
  (( tcp_count += tcp, tls_count += tls, done_count += ok ))
  case "$stage/$last_reason" in
    TCP/TIMEOUT) (( timeouts += 1 )) ;;
    TCP/UNREACHABLE) (( unreachable += 1 )) ;;
    TCP/REFUSED) (( refused += 1 )) ;;
    HEADERS/*) (( before_headers += 1 )) ;;
    TLS/*) (( tls_errors += 1 )) ;;
    BODY/TIMEOUT)
      if (( stalled )) && [[ $code == 2?? && $bytes =~ ^[1-9][0-9]{0,10}$ ]]; then
        (( quiet += 1 ))
        timed_sizes="$timed_sizes $bytes"
        if (( min_size == 0 || bytes < min_size )); then min_size=$bytes; fi
        if (( bytes > max_size )); then max_size=$bytes; fi
      fi ;;
    DONE/HTTP_ERROR)
      case "$code" in
        403) (( forbidden += 1 )) ;;
        451) (( legal += 1 )) ;;
        5??) (( server_errors += 1 )) ;;
      esac ;;
  esac
  case $stage in
    LOCAL) (( local_count += 1 )) ;;
    CERT) (( cert_count += 1 )) ;;
    BODY) (( broken += 1, pauses += stalled )); offsets="$offsets $bytes" ;;
    DONE)
      case $code in
        2??) (( good += 1 )) ;;
        3??) (( redirects += 1 )) ;;
        4??|5??) (( errors += 1 )) ;;
      esac ;;
  esac
}

# Из каждого финального HTTP-ответа оставляем уникальные значения в порядке появления.
compact_headers() {
  awk '
    {
      for (i=1;i<NF;i++) {
        k=$i
        v=$(i+1)
        if (k=="cf-ray:") {
          sub(/^.*-/,"",v)
          if (v !~ /^[A-Z][A-Z][A-Z]$/) continue
        }
        if (v !~ /^[a-zA-Z0-9._-]+$/ || seen[k,v]++) continue
        val[k]=val[k] (val[k]?", ":"") v
      }
    }
    END {
      if (val["cf-ray:"] || val["cf-cache-status:"]) {
        printf "  Cloudflare"
        if (val["cf-ray:"]) printf " · %s", val["cf-ray:"]
        if (val["cf-cache-status:"]) printf " · кэш %s", val["cf-cache-status:"]
        printf "\n"
      }
      if (val["content-length:"] || val["content-encoding:"]) {
        printf "  Ответ"
        if (val["content-length:"]) printf " · content-length: %s", val["content-length:"]
        if (val["content-encoding:"]) printf " · %s", val["content-encoding:"]
        printf "\n"
      }
    }' "$tmp/selected"
}

# Проверка заявленного издателя для прямого подключения без отключения проверки curl.
check_issuer() {
  [[ -n $timer ]] && have openssl || return 0
  local issuer
  issuer=$(bounded "$limit" openssl s_client -connect "$endpoint:$port" -servername "$domain" \
           </dev/null 2>/dev/null | openssl x509 -noout -issuer 2>/dev/null)
  if printf '%s\n' "$issuer" | grep -Eiq 'Cloudflare Origin (SSL Certificate Authority|CA)([^a-z]|$)'; then
    origin_hint=1
    echo '  Издатель похож на Cloudflare Origin CA. Такой сертификат предназначен для связи с Cloudflare.'
  fi
}

summary() {
  if (( ! verbose )) && [[ -n $domain ]]; then
    if [[ -s $tmp/selected ]]; then compact_headers; fi
    if [[ -n $plain_status ]]; then
      printf '  HTTP 80 · коды%s' "$plain_status"
      if [[ $plain_status == *000* ]]; then printf ' (000 = нет ответа)'; fi
      printf '\n'
    fi
    if [[ -n $control && $ip == $direct ]]; then echo "  Контрольный TLS · $control · $other_tls/$attempts"; fi
    if (( redirects )); then echo '  Конечный URL после редиректа не проверялся.'; fi
    return
  fi
  printf '\nИтог для %s:%s, попыток %s\n' "$endpoint" "$port" "$attempts"
  printf 'TCP %d/%d' "$tcp_count" "$attempts"
  if [[ -z $domain ]]; then
    echo '. Для проверки конкретного сайта укажите --domain.'
    return
  fi
  (( port != 80 )) && printf ', TLS с проверкой имени %d/%d' "$tls_count" "$attempts"
  printf ', GET завершён %d/%d (2xx=%d, 3xx=%d, 4xx/5xx=%d)\n' \
    "$done_count" "$attempts" "$good" "$redirects" "$errors"
  if (( port != 80 )); then
    if (( ! https_only )); then echo "Дополнительно: TCP 80 доступен $plain/$attempts."; fi
    if [[ -n $control && $ip == $direct ]]; then echo "Контрольный TLS ($control): $other_tls/$attempts."; fi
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
    if (( pauses )); then echo "Пауза перед таймаутом ≥3 с после получения данных: $pauses/$attempts."; fi
    echo 'Повторите с большим таймаутом на одном статическом файле известного размера.'
  fi
  if (( errors )); then echo 'Получен HTTP 4xx/5xx. Проверьте URL, WAF, геоправила и журналы сервера.'; fi
  if (( redirects )); then echo 'Ответ 3xx. Конечный адрес не проверен.'; fi
  if (( good == attempts )); then echo 'Все GET завершились с 2xx с этой точки измерения.'; fi
}

# Сторонние источники. Их ответ не подменяет сетевые измерения.
lookup_registry() {
  local query=$1 url http rc result
  local -a flags
  flags=(-q -sS --connect-timeout 5 --max-time 15 --max-filesize 262144
         --proto '=https' -w '%{http_code}' -o "$tmp/registry")
  if [[ $registry == --rkn ]]; then
    url="https://rkn-test.ru/api/check?domain=$query"
    http=$(curl "${flags[@]}" "$url" 2>"$tmp/api-error")
    rc=$?
  else
    url="https://proxy.seyka.ru/v1/redirekto/rkn?query=$query&limit=1"
    # Передаём заголовок через stdin.
    http=$(printf 'Authorization: Bearer %s\n' "$api_key" |
      curl "${flags[@]}" -H @- "$url" 2>"$tmp/api-error")
    rc=$?
  fi
  printf '  %s  ' "$query"
  if (( rc )) || [[ $http != 200 ]]; then
    case "$rc/$http" in
      28/*) echo 'UNKNOWN · сервис проверки не ответил вовремя. Статус в реестре неизвестен.' ;;
      0/429) echo 'UNKNOWN · превышен лимит запросов к сервису (HTTP 429).' ;;
      6/*) echo 'UNKNOWN · не удалось получить адрес сервиса проверки.' ;;
      *) echo "UNKNOWN · ошибка обращения к сервису (HTTP=${http:-000}, curl=$rc)" ;;
    esac
    return
  fi
  result=$(python3 -I -c '
import json,sys
def check(doc, provider, query):
    if not isinstance(doc,dict) or doc.get("error"):
        return "UNKNOWN"
    if provider == "--rkn":
        if doc.get("success") is not True or doc.get("status") == "error":
            return "UNKNOWN"
        if doc.get("domain","").lower() != query.lower():
            return "UNKNOWN (другой домен)"
        item = doc["checks"]["registry"].get("in_registry")
        cache = " (кэш API)" if doc.get("cached") is True else ""
    else:
        if doc.get("query","").lower() != query.lower():
            return "UNKNOWN (другой запрос)"
        item = doc.get("domainBlocked")
        cache = ""
        if item is False:
            if doc.get("ipCollision") is True:
                return "IP_COLLISION (совпадение по общему IP)"
            if doc.get("ipCollision") is not False or doc.get("matches") != []:
                return "UNKNOWN"
    if type(item) != bool:
        return "UNKNOWN"
    return ("FOUND" if item else "NOT_FOUND") + cache
try:
    print(check(json.load(sys.stdin), *sys.argv[1:]))
except (ValueError, TypeError, KeyError, AttributeError, RecursionError):
    print("UNKNOWN (формат ответа)")
' "$registry" "$query" <"$tmp/registry")
  case $result in
    FOUND*) echo "$result · есть совпадение, сверьте объект и основание в реестре РКН" ;;
    NOT_FOUND*) echo "$result · источник не нашёл записи, сетевые ограничения возможны" ;;
    *) echo "${result:-UNKNOWN}" ;;
  esac
}

registry_report() {
  [[ -n $registry ]] || return 0
  if [[ $registry == --rkn ]]; then
    echo 'Сторонняя проверка реестра через rkn-test.ru (только домен)'
    lookup_registry "$domain"
  else
    echo 'Сторонняя проверка реестра через Сейку'
    if [[ -n $domain ]]; then lookup_registry "$domain"; fi
    if [[ -n $direct ]]; then lookup_registry "$direct"; fi
  fi
  echo 'Официальная проверка https://blocklist.rkn.gov.ru/'
}

# Диагноз описывает наблюдаемый этап. Совпадение с базой не меняет правило.
diagnose() {
  if (( local_count == attempts )); then
    echo '  Вывод · Проверка остановилась на клиенте. Сначала устраните локальную ошибку.'
  elif (( unreachable == attempts )); then
    echo "  Вывод · Нет маршрута IPv$af для подключения к порту $port. Проверьте сеть и правила доступа." 
  elif (( timeouts == attempts )); then
    if (( ping_ok && ! https_only && port != 80 && tcp80_timeouts == attempts )); then
      echo "  IP отвечает на ping, но TCP $port и 80 не отвечают. Возможна фильтрация по IP или портам."
    fi
    echo "  Вывод · TCP не установился за $limit с. Возможны потери, фильтрация по IP/порту или firewall."
    if [[ -n $domain ]]; then
      echo '  В этих запросах имя сайта по TLS и HTTP ещё не передавалось.'
    fi
  elif (( refused == attempts )); then
    echo '  Вывод · Активный отказ TCP. Проверьте, слушает ли сервис порт и нет ли правила REJECT.'
  elif [[ -z $domain ]]; then
    if (( tcp_count < attempts )); then echo '  Вывод · Есть ошибки TCP. Проверьте коды попыток и доступность сервиса.'; fi
  elif (( cert_count == attempts )); then
    echo '  Вывод · Не прошла проверка сертификата. Проверьте имя, цепочку доверия и время.'
  elif (( tls_errors == attempts )); then
    if (( other_tls == attempts )); then
      echo '  Вывод · TLS контрольного сайта работает. Возможны настройки виртуального хоста или фильтрация по SNI.'
    else
      echo '  Вывод · TCP работает, TLS не завершён. Проверьте TLS на сервере и доступ из другой сети.'
    fi
  elif (( before_headers == attempts )); then
    echo '  Вывод · Нет итогового статуса HTTP. Проверьте задержки приложения, прокси и канала.'
  elif (( legal == attempts )); then
    echo '  Вывод · HTTP 451 сообщает о правовом ограничении. По статусу нельзя определить орган или оборудование.'
  elif (( forbidden == attempts )); then
    echo '  Вывод · Получен HTTP 403. Проверьте права, правила WAF и ограничения по стране.'
  elif (( server_errors == attempts )); then
    echo '  Вывод · Ответы 5xx. Проверьте сервер, прокси и соединение между ними.'
  elif (( quiet == attempts && attempts >= 3 && (max_size-min_size)*10 <= max_size )); then
    echo "  Вывод · Загрузка замирает после $min_size–$max_size байт. Каждый раз пауза ≥3 с."
    echo '  Возможны фильтрация трафика, в том числе ТСПУ, потери в сети или сбой сервера/CDN.'
    echo '  Подтвердить ТСПУ по этому замеру нельзя. Сравните один статический файл из двух сетей.'
  elif (( quiet == attempts && attempts >= 2 )); then
    echo "  Вывод · Во всех попытках передача остановилась на ≥3 с. Получено $min_size–$max_size байт."
  elif (( broken == attempts )); then
    echo '  Вывод · Ответ начался, но проверка тела не пройдена. Сравните размер файла и увеличьте таймаут.'
  elif (( errors == attempts )); then
    echo '  Вывод · Получены HTTP-ошибки. Проверьте адрес страницы и журналы веб-сервера.'
  elif (( done_count != attempts || errors )); then
    echo '  Вывод · Результаты различаются. Повторите проверку того же ресурса из другой сети.'
  elif (( good == attempts )); then
    echo '  Вывод · Все загрузки завершены с 2xx из этой сети.'
  fi
}

check_target() {
  local ip=$1 source=$2 af=4 endpoint=$1 ping_ok=0 unreachable=0
  if [[ $ip == *:* ]]; then af=6; endpoint="[$ip]"; fi
  local tcp_count=0 tls_count=0 cert_count=0 local_count=0 done_count=0 broken=0 offsets=''
  local good=0 redirects=0 errors=0 plain=0 other_tls=0 bare=0 attempt pauses=0
  local tcp tls ok stage code bytes stalled outcome=FAIL tcp_result main_result other_result
  local ray_count=0 tcp80_timeouts=0 origin_hint=0 timed_sizes=''
  local last_reason='' timeouts=0 refused=0 before_headers=0 tls_errors=0 quiet=0
  local min_size=0 max_size=0 forbidden=0 legal=0 server_errors=0
  local last_headers='' plain_status='' label tint=$red
  : >"$tmp/selected"
  printf '\n=== %s | %s:%s ===\n' "$source" "$endpoint" "$port"
  ping_check
  if [[ -z $domain && $verbose == 0 ]]; then
    printf '  №  %-17s' "TCP $port"
    if (( port != 80 && ! https_only )); then printf '  TCP 80'; fi
    printf '\n'
  elif (( ! verbose )); then
    echo '  №  HTTP   Код    TCP   +TLS    TTFB   Всего       Байт  Результат'
  fi
  for ((attempt=1; attempt<=attempts; attempt++)); do
    if (( verbose )); then printf '\n[%d/%d] %s UTC\n' "$attempt" "$attempts" "$(date -u '+%H:%M:%S')"; fi
    if [[ -z $domain ]]; then
      if tcp_only "$port"; then (( tcp_count += 1 )); fi
      main_result=$tcp_result other_result=''
      case $main_result in
        TIMEOUT) (( timeouts += 1 )) ;;
        UNREACHABLE) (( unreachable += 1 )) ;;
        REFUSED) (( refused += 1 )) ;;
        PERMISSION) (( local_count += 1 )) ;;
      esac
      if (( port != 80 && ! https_only )); then
        tcp_only 80; other_result=$tcp_result
        if [[ $other_result == TIMEOUT ]]; then (( tcp80_timeouts += 1 )); fi
      fi
      if (( ! verbose )); then printf '%3d  %-17s  %s\n' "$attempt" "$main_result" "$other_result"; fi
    elif (( port == 80 )); then
      web http "$domain" 80 "$path" "$expected"
      record_primary
    else
      web https "$domain" "$port" "$path" "$expected"
      record_primary
      if [[ -n $control && $ip == $direct ]]; then
        web https "$control" "$port" /
        (( other_tls += tls ))
      fi
      if (( ! https_only )); then
        web http "$domain" 80 /
        (( plain += tcp ))
        if [[ $stage == TCP && $last_reason == TIMEOUT ]]; then (( tcp80_timeouts += 1 )); fi
      fi
    fi
    if (( attempt < attempts )); then sleep 1; fi
  done
  if (( port != 80 )) && [[ -z $domain || $verbose == 1 ]]; then
    if (( tcp_count )); then
      if [[ -n $domain ]]; then handshake "$domain"; fi
      handshake ''
    elif (( verbose )); then
      echo 'TLS: пропуск дополнительных рукопожатий, нет успешного TCP.'
    fi
  fi
  route_check
  summary
  if (( ! verbose )); then diagnose; fi
  if [[ -n $domain && $ip == "$direct" ]] && (( cert_count == attempts )); then
    check_issuer
    direct_cert=1
    direct_origin_hint=$origin_hint
  fi
  if [[ -z $domain ]]; then
    if (( tcp_count == attempts )); then outcome=TCP_OK; fi
  elif (( good == attempts )); then
    outcome=OK
  elif [[ -z $expected ]] && (( done_count == attempts && errors == 0 )); then
    outcome=REDIRECT
  fi
  if [[ $outcome == FAIL && $exit_code == 0 ]]; then exit_code=1; fi
  if [[ -n $domain ]]; then
    if [[ $source != IP ]]; then
      (( dns_targets += 1, trials += attempts, completed += good, moved += redirects ))
      if [[ $af == 6 ]]; then
        (( tests6 += attempts, passed6 += good, unreachable6 += unreachable ))
      else
        (( tests4 += attempts, passed4 += good ))
      fi
      if (( ray_count == attempts )); then
        (( cf_targets += 1 ))
        if [[ $outcome == OK && $ip != "$direct" ]]; then (( cf_ok += 1 )); fi
        if (( quiet == attempts && attempts >= 2 )); then
          (( cf_stalls += 1 ))
          printf '%s\n' $timed_sizes >>"$tmp/sizes"
        fi
      fi
    fi
    if (( compare )); then
      if [[ $ip == "$direct" ]]; then direct_result=$outcome
      else
        (( extra_count += 1 ))
        if [[ $outcome == OK ]]; then (( extra_ok += 1 )); fi
      fi
    fi
    if (( verbose )); then
      label="$outcome  TCP=$tcp_count/$attempts  2xx=$good/$attempts  3xx=$redirects  BODY_ERR=$broken"
    elif [[ $outcome == OK ]]; then
      label="Загружено $good/$attempts"; tint=$green
    elif [[ $outcome == REDIRECT ]]; then
      label="Редиректы $redirects/$attempts"; tint=$yellow
    elif (( local_count == attempts )); then label='Ошибка клиента'
    elif (( unreachable == attempts )); then label="Нет маршрута IPv$af"
    elif (( tcp_count == 0 )); then label="Нет TCP · 0/$attempts"
    elif (( cert_count == attempts )); then label='Ошибка сертификата'
    elif (( port != 80 && tls_count == 0 )); then label='Сбой TLS'
    elif (( broken )); then label="Загружено $good/$attempts · ошибок передачи $broken"
    elif (( errors )); then label="Ошибок HTTP $errors/$attempts"
    else label="Загружено $good/$attempts · есть сбои"; fi
    printf '  %-8s %-15s  %s%s%s\n' "$source" "$ip" "$tint" "$label" "$reset" >>"$tmp/results"
  fi
}

# Сравниваем только основные запросы сайта по адресам DNS.
site_report() {
  if (( tests4 && tests6 )); then
    echo "  По семействам · IPv4 $passed4/$tests4 · IPv6 $passed6/$tests6 полных ответов 2xx"
    if (( passed4 == tests4 && unreachable6 == tests6 )); then
      echo "  IPv4 работает. Не удалось установить соединение по IPv6 с портом $port."
    fi
  fi
  if (( cf_stalls >= 2 )); then
    echo "  Cloudflare · пауза ≥3 с до таймаута при каждой загрузке с $cf_stalls из $cf_targets адресов."
    # Самый большой диапазон с разбросом до 10% от верхней границы.
    sort -n "$tmp/sizes" | awk '
      { x[NR]=$1; if (!i) i=1
        while ((x[NR]-x[i])*10>x[NR]) i++
        if (NR-i+1>best) {best=NR-i+1; lo=x[i]; hi=x[NR]}
      }
      END {
        if (best>=3 && best*5>=NR*4) {
          printf "  В %d из %d попыток получено %d–%d байт", best, NR, lo, hi
          if (best<NR) printf " (все попытки %d–%d)",x[1],x[NR]
          print "."
        }
      }'
    if (( cf_stalls == dns_targets && attempts >= 3 )); then
      echo '  Сбой повторяется на разных адресах Cloudflare. Возможна фильтрация трафика CDN.'
      echo '  Для проверки сравните тот же файл из другой сети. По замерам нельзя установить участие ТСПУ.'
    fi
  fi
  if (( trials == 0 )); then
    echo 'Итог · Не удалось получить адрес сайта для проверки. Проверьте имя и настройки DNS.'
  elif (( completed == trials && dns_rc == 0 && ! truncated )); then
    echo "Итог · Страница загружена во всех попытках ($completed/$trials) по проверенным адресам DNS."
  elif (( completed == trials )); then
    echo "Итог · Страница загрузилась $completed/$trials раз. Проверены не все адреса."
  elif (( completed + moved == trials )); then
    echo 'Итог · Сайт отвечает перенаправлением. Проверьте конечный адрес в браузере.'
  elif (( completed )); then
    echo "Итог · Страница загрузилась только в $completed из $trials попыток. Сравните адреса выше."
  else
    echo "Итог · Ни одна попытка не завершилась полной загрузкой с кодом 2xx (0/$trials)."
  fi
}

main() {
  local api_key='' timer='' candidate tmp
  export -n api_key
  if [[ -n ${SEYKA_API_KEY:-} ]]; then api_key=$SEYKA_API_KEY; unset SEYKA_API_KEY; fi
  parse_args "$@"
  local direct_cert=0 direct_origin_hint=0 dns_targets=0 cf_targets=0 cf_stalls=0 cf_ok=0 truncated=0
  local trials=0 completed=0 moved=0 tests4=0 tests6=0 passed4=0 passed6=0 unreachable6=0
  local direct_result='' extra_ok=0 extra_count=0
  local all_records='' direct=$ip source count4=0 count6=0 dns_rc=0 exit_code=0
  local red='' green='' yellow='' reset=''
  if [[ -t 1 && -z ${NO_COLOR:-} && ${TERM:-} != dumb ]] && (( ! verbose )); then
    red=$'\033[31m' green=$'\033[32m' yellow=$'\033[33m' reset=$'\033[0m'
  fi
  local observer=0 version major minor connect_limit=$limit
  for candidate in timeout gtimeout perl; do
    if have "$candidate"; then timer=$candidate; break; fi
  done
  if [[ -n $domain ]]; then
    have curl || die 'Установите curl для проверки сайта, даже если скрипт скачан через wget'
    version=$(curl -q -V)
    if [[ $family != 4 && $version != *IPv6* ]]; then die 'В этой сборке curl нет поддержки IPv6. Используйте -4 для IPv4.'; fi
    if [[ $proto == --http2 && $version != *HTTP2* ]]; then die 'В этой сборке curl нет HTTP/2'; fi
    if have python3 && [[ $version =~ ^curl[[:space:]]+([0-9]+)\.([0-9]+) ]]; then
      major=${BASH_REMATCH[1]} minor=${BASH_REMATCH[2]}
      if (( major > 7 || (major == 7 && minor >= 63) )); then observer=1; fi
    fi
  elif [[ -z $timer ]]; then
    die 'Для TCP нужен timeout, gtimeout или Perl'
  fi
  tmp=$(mktemp -d /tmp/ip-check.XXXXXXXX) || die 'Не удалось создать временный каталог'
  trap 'rm -rf -- "$tmp"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM HUP
  printf '=== ip-check 2.1 | %s | %s | таймаут %s с ===\n' \
    "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "${domain:-$direct}" "$limit"
  if [[ -n $domain ]]; then
    if (( verbose )); then
      echo "GET до 1 МиБ/с. Лимит подключения $connect_limit с. Время в секундах от старта запроса."
    else
      echo "Время в мс · +TLS отдельно от TCP · TTFB и итог от старта · подключение до $connect_limit с"
    fi
    if (( ! observer )); then echo 'Без измерения пауз. Нужны Python 3 и curl 7.63+.'; fi
    resolve_targets || dns_rc=$?
    if (( dns_rc != 0 )) && [[ -z $direct || $compare == 1 ]]; then exit_code=$dns_rc; fi
  fi
  registry_report
  if [[ -n $direct ]]; then
    source=IP
    if [[ " $all_records " == *" $direct "* ]]; then source=IP+DNS; fi
    check_target "$direct" "$source"
  fi
  if [[ -z $direct || $compare == 1 ]]; then
    for candidate in $all_records; do
      if [[ $candidate == *:* ]]; then
        (( count6 += 1 ))
        if (( count6 > 8 )); then
          if (( count6 == 9 )); then echo 'Проверены только первые 8 IPv6.'; fi
          truncated=1; exit_code=1; continue
        fi
      else
        (( count4 += 1 ))
        if (( count4 > 8 )); then
          if (( count4 == 9 )); then echo 'Проверены только первые 8 IPv4.'; fi
          truncated=1; exit_code=1; continue
        fi
      fi
      if [[ $candidate != "$direct" ]]; then check_target "$candidate" DNS; fi
    done
  fi
  if [[ -s $tmp/results ]]; then
    printf '\nСводка основных GET для %s%s\n' "$domain" "$path"
    cat "$tmp/results"
  fi
  if (( compare )); then
    if (( dns_rc != 0 )); then echo 'Сравнение неполное. Не удалось получить все данные DNS.'
    elif (( extra_count == 0 )); then echo 'В DNS только указанный IP. Независимого адреса для сравнения нет.'
    elif (( direct_cert && cf_ok )); then
      echo '  Через Cloudflare страница загружается. При прямом подключении клиент не принял сертификат.'
      if (( ! direct_origin_hint )); then echo '  Проверьте издателя на сервере. Если установлен Cloudflare Origin CA, прямой клиент может ему не доверять.'; fi
    elif (( direct_cert && extra_ok )); then
      echo '  Через DNS сайт отвечает. Отдельно проверьте сертификат и имя узла на указанном IP.'
    elif [[ $direct_result == FAIL ]] && (( extra_ok > 0 )); then
      echo 'По указанному IP есть сбой, через другой адрес DNS получены 2xx. Проверьте правила прямого доступа.'
    elif [[ $direct_result == OK ]] && (( extra_ok < extra_count )); then
      echo 'Прямой GET успешен. Проверьте ответы и настройки остальных адресов DNS.'
    fi
  fi
  if [[ -n $domain && ( -z $direct || $compare == 1 ) ]]; then
    site_report
  elif [[ -n $domain ]]; then
    echo 'Итог · Проверен только указанный IP. Для сравнения с адресами DNS добавьте --compare.'
  fi
  if (( exit_code && cf_stalls < 2 )); then echo 'Для локализации сбоя сравните тот же запрос из другой сети.'; fi
  exit "$exit_code"
}

main "$@" </dev/null
