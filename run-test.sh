#!/bin/bash
# Launcher per i test di carico k6 sull'EC2: genera le options k6 dagli argomenti (o usa un test type
# esistente), avvia in background staccato dalla sessione SSM, mostra stato/log, archivia su S3 e libera il disco.
#
#   ./run-test.sh start --script src/X.js [opzioni] [-- KEY=VAL ...]   avvia in background (output leggero)
#   ./run-test.sh plan  [--script src/X.js] [opzioni]                 stampa solo le options k6 generate
#   ./run-test.sh list                                               run in outputs/ (dimensione, stato, spazio)
#   ./run-test.sh status [run] | logs [run] | stop [run]
#   ./run-test.sh archive <run>                                      tar.gz in streaming su S3, verifica sha256,
#                                                                    chiede se cancellare
#
# Script ed env:
#   --script FILE                script k6 (obbligatorio per start; o variabile K6_SCRIPT). Deve leggere le options
#                                da modules/test-types/$TEST_TYPE.json, come quasi tutti gli script del repo:
#                                gli script con options scritte nel codice (w7w6F24Test.js, ...) vengono rifiutati
#   --env-file FILE              env file k6 (o variabile ENV_FILE); obbligatorio, salvo default del profilo script
#   --exec FUNZIONE              funzione esportata da eseguire negli scenari generati (default: export default)
#
# Carico (generano outputs/<run>/k6-options.json):
#   --rate N --duration D        constant-arrival-rate (D: 45m, 1h, 3h3m20s, ...)
#   --ramp "T1:D1,T2:D2,..."     ramping-arrival-rate: ogni stage porta il rate a T in D (target uguale al
#                                precedente = mantenimento); --start-rate N (default 0)
#   --vus N --iterations N --max-duration D   shared-iterations
#   --then-rate N --then-duration D           seconda fase a rate costante dopo la prima
#   --max-vus N                  (rate) default rate*3; preAllocatedVUs = rate/2
#   --test-type NOME             usa un JSON esistente di src/modules/test-types invece di generarlo
#
# Soglie (interrompono la run, valutate dopo 1 minuto):
#   --threshold-name NOME        richieste taggate name:NOME (default dal profilo script, altrimenti tutte le richieste)
#   --global-thresholds          forza le soglie su tutte le richieste anche se il profilo indica un nome
#   --p99 MS (default 1500)  --max-fail R (default 0.01)  --max-dropped N (default 1% delle iterazioni previste)
#
# Scenari aggiuntivi in parallelo (lo script deve esportare le funzioni "exec" di quegli scenari):
#   --add-scenarios NOME         aggiunge gli scenari di src/modules/test-types/NOME.json
#   --add-start D                ritardo di avvio (default: inizio di --then-rate se presente, altrimenti 0s)
#   --add-hold D                 nuova durata degli stage di mantenimento al picco degli scenari aggiunti
#   --with-notifications         scorciatoia PN-20853: --add-scenarios notificationsW7W6F24 (stessi scenari di
#                                w7w6F24Test.js) con script src/PaymentEventsWithNotificationsTest.js; l'env file
#                                deve contenere BASE_PATH, API_KEY, PA_TAX_ID. --notif-hold/--notif-start = --add-*
#
# Altro: --name NOME (nome run), --prefix P (prefisso del nome run, default dal profilo script),
#        --full-output (riattiva --http-debug e --out json: solo run brevi, 2000 req/s x 1h ~ 37GB).
# Dopo "--": KEY=VAL passate a k6 come env; sovrascrivono l'env file.
#
# Profili script (script_profile): aggiungono default e controlli per uno script preciso.
#   PaymentEventsTest.js e PaymentEventsWithNotificationsTest.js: env credentials/payment-test.env, soglie su
#   producePayment, prefisso "payment", MAX_EVENTS/ITERATION_OFFSET negli scenari, SEND_EVENT_RATIO obbligatorio
#   (conferma sopra 0.06). Tutti gli altri script: nessun default, soglie globali, prefisso = nome dello script.
#
# Variabili: S3_ARCHIVE (default s3://pn-temporary-load-test-core-test, nella radice come le altre run del team)
set -euo pipefail
cd "$(dirname "$0")"

S3_ARCHIVE=${S3_ARCHIVE:-s3://pn-temporary-load-test-core-test}
TYPES=src/modules/test-types
OUT=outputs

die() { echo "ERRORE: $*" >&2; exit 1; }
usage() { sed -n '2,/^set -euo/p' "$0" | grep '^#' | sed 's/^# \{0,1\}//'; exit 1; }
last_run() { ls -1t "$OUT" 2>/dev/null | head -1; }
container_of() { echo "k6_$1"; }
is_running() { [ -n "$(docker ps -q -f name="^$(container_of "$1")$")" ]; }
to_sec() { # 1h30m20s -> 5420
  local d=$1 s=0
  [[ $d =~ ^([0-9]+h)?([0-9]+m)?([0-9]+s)?$ && -n $d ]] || die "durata non valida: $d"
  [[ $d =~ ([0-9]+)h ]] && s=$((s + BASH_REMATCH[1] * 3600))
  [[ $d =~ ([0-9]+)m ]] && s=$((s + BASH_REMATCH[1] * 60))
  [[ $d =~ ([0-9]+)s ]] && s=$((s + BASH_REMATCH[1]))
  echo $s
}
half() { echo $(( $1 / 2 > 1 ? $1 / 2 : 1 )); }

# Default e controlli specifici di uno script. Per aggiungere uno script: un nuovo ramo del case.
script_profile() {
  prof_env= prof_thr= prof_ratio=false prof_counters=false
  prof_prefix=$(basename "${script:-run}" .js | tr '[:upper:]' '[:lower:]')
  case "$(basename "${script:-}")" in
    PaymentEventsTest.js|PaymentEventsWithNotificationsTest.js)
      prof_env=credentials/payment-test.env prof_thr=producePayment prof_prefix=payment
      prof_ratio=true prof_counters=true;;
  esac
}

parse_load() {
  script=${K6_SCRIPT:-} env_file=${ENV_FILE:-} exec_fn=
  ramp= start_rate=0 rate= duration= vus= iterations= max_duration= then_rate= then_duration= max_vus= max_dropped=
  p99=1500 max_fail=0.01 thr_name= thr_name_set=false global_thr=false test_type= name= prefix= full_output=false
  add_scenarios= add_start= add_hold= with_notif=false extra_env=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --script) script=$2; shift 2;;        --env-file) env_file=$2; shift 2;;
      --exec) exec_fn=$2; shift 2;;
      --rate) rate=$2; shift 2;;            --duration) duration=$2; shift 2;;
      --ramp) ramp=$2; shift 2;;            --start-rate) start_rate=$2; shift 2;;
      --vus) vus=$2; shift 2;;              --iterations) iterations=$2; shift 2;;
      --max-duration) max_duration=$2; shift 2;;
      --then-rate) then_rate=$2; shift 2;;  --then-duration) then_duration=$2; shift 2;;
      --max-vus) max_vus=$2; shift 2;;      --max-dropped) max_dropped=$2; shift 2;;
      --p99) p99=$2; shift 2;;              --max-fail) max_fail=$2; shift 2;;
      --threshold-name) thr_name=$2; thr_name_set=true; shift 2;;
      --global-thresholds) global_thr=true; shift;;
      --test-type) test_type=$2; shift 2;;  --name) name=$2; shift 2;;
      --prefix) prefix=$2; shift 2;;        --full-output) full_output=true; shift;;
      --add-scenarios) add_scenarios=$2; shift 2;;
      --add-start|--notif-start) add_start=$2; shift 2;;
      --add-hold|--notif-hold) add_hold=$2; shift 2;;
      --with-notifications) with_notif=true; shift;;
      --) shift; extra_env=("$@"); break;;
      *) die "opzione sconosciuta: $1 (vedi $0 senza argomenti)";;
    esac
  done
  if [ "$with_notif" == "true" ]; then
    [ -z "$add_scenarios" ] || [ "$add_scenarios" == notificationsW7W6F24 ] || die "--with-notifications non si combina con --add-scenarios"
    add_scenarios=notificationsW7W6F24
    script=${script:-src/PaymentEventsWithNotificationsTest.js}
  fi
  script_profile
  env_file=${env_file:-$prof_env}
  prefix=${prefix:-$prof_prefix}
  [ "$thr_name_set" == "true" ] || thr_name=$prof_thr
  [ "$global_thr" == "true" ] && thr_name=
  if [ -n "$add_scenarios" ]; then
    [ -z "$test_type" ] || die "--add-scenarios/--with-notifications non si combinano con --test-type"
    [ -f "$TYPES/$add_scenarios.json" ] || die "$TYPES/$add_scenarios.json inesistente"
  fi
  [ -z "$add_start$add_hold" ] || [ -n "$add_scenarios" ] || die "--add-start/--add-hold richiedono --add-scenarios"
  [ -z "$add_hold" ] || to_sec "$add_hold" > /dev/null
  [ -z "$add_start" ] || to_sec "$add_start" > /dev/null
  return 0
}

gen_options() { # stampa il JSON delle options k6
  local sel="" thr first first_events=0 exec_attr="" max_d
  [ -n "$thr_name" ] && sel="{name:$thr_name}"
  [ -n "$exec_fn" ] && exec_attr=", \"exec\": \"$exec_fn\""
  counters() { [ "$prof_counters" == "true" ] && echo ", \"env\": { \"$1\": \"$2\" }" || true; }
  thr="\"http_req_failed$sel\": [{ \"threshold\": \"rate<$max_fail\", \"abortOnFail\": true, \"delayAbortEval\": \"1m\" }],
        \"http_req_duration$sel\": [{ \"threshold\": \"p(99)<$p99\", \"abortOnFail\": true, \"delayAbortEval\": \"1m\" }]"
  if [ -n "$ramp" ]; then
    local stages="" prev=$start_rate peak=$start_rate total=0 sec st target dur
    IFS=',' read -ra st <<< "$ramp"
    for s in "${st[@]}"; do
      [[ $s =~ ^([0-9]+):([0-9hms]+)$ ]] || die "stage non valido: $s (formato target:durata)"
      target=${BASH_REMATCH[1]}; dur=${BASH_REMATCH[2]}; sec=$(to_sec "$dur")
      first_events=$(( first_events + (prev + target) * sec / 2 ))
      total=$((total + sec)); prev=$target; [ "$target" -gt "$peak" ] && peak=$target
      stages="$stages${stages:+, }{ \"target\": $target, \"duration\": \"$dur\" }"
    done
    duration="${total}s"
    first="\"main\": { \"executor\": \"ramping-arrival-rate\", \"startRate\": $start_rate, \"timeUnit\": \"1s\",
            \"stages\": [ $stages ], \"gracefulStop\": \"30s\",
            \"preAllocatedVUs\": $(half "$peak"), \"maxVUs\": ${max_vus:-$((peak * 3))}$exec_attr$(counters MAX_EVENTS "$first_events") }"
  elif [ -n "$rate" ]; then
    [ -n "$duration" ] || die "--rate richiede --duration"
    first_events=$((rate * $(to_sec "$duration")))
    first="\"main\": { \"executor\": \"constant-arrival-rate\", \"rate\": $rate, \"timeUnit\": \"1s\", \"duration\": \"$duration\",
            \"gracefulStop\": \"30s\", \"preAllocatedVUs\": $(half "$rate"), \"maxVUs\": ${max_vus:-$((rate * 3))}$exec_attr$(counters MAX_EVENTS "$first_events") }"
  elif [ -n "$iterations" ]; then
    [ -n "$vus" ] && [ -n "$max_duration" ] || die "--iterations richiede --vus e --max-duration"
    first_events=$iterations
    first="\"main\": { \"executor\": \"shared-iterations\", \"vus\": $vus, \"iterations\": $iterations,
            \"maxDuration\": \"$max_duration\", \"gracefulStop\": \"10s\"$exec_attr$(counters MAX_EVENTS "$iterations") }"
  else
    die "serve --rate/--duration, --ramp, --iterations/--vus/--max-duration oppure --test-type"
  fi
  if [ -n "$ramp$rate" ]; then
    max_d=${max_dropped:-$((first_events / 100 > 1 ? first_events / 100 : 1))}
    thr="$thr,
        \"dropped_iterations{scenario:main}\": [{ \"threshold\": \"count<$max_d\", \"abortOnFail\": true, \"delayAbortEval\": \"1m\" }]"
  fi
  local second=""
  if [ -n "$then_rate" ]; then
    [ -n "$then_duration" ] || die "--then-rate richiede --then-duration"
    second=",
    \"steady\": { \"executor\": \"constant-arrival-rate\", \"startTime\": \"${duration:-$max_duration}\", \"rate\": $then_rate,
            \"timeUnit\": \"1s\", \"duration\": \"$then_duration\", \"preAllocatedVUs\": $(half "$then_rate"),
            \"maxVUs\": $((then_rate * 5))$exec_attr$(counters ITERATION_OFFSET "$first_events") }"
  fi
  local base
  base=$(cat <<EOF
{
    "setupTimeout": "240s",
    "maxRedirects": 0,
    "summaryTrendStats": ["avg", "min", "med", "max", "p(95)", "p(99)", "p(99.99)", "count"],
    "scenarios": {
    $first$second
    },
    "thresholds": {
        $thr
    }
}
EOF
)
  if [ -z "$add_scenarios" ]; then echo "$base"; return; fi
  # scenari aggiuntivi: default all'inizio della seconda fase (traffico a regime), non durante la prima
  if [ -z "$add_start" ]; then
    if [ -n "$then_rate" ]; then add_start=${duration:-$max_duration}; else add_start=0s; fi
  fi
  command -v python3 > /dev/null || die "--add-scenarios richiede python3"
  echo "$base" | python3 -c '
import json, re, sys
def sec(d):
    m = re.fullmatch(r"(?:(\d+)h)?(?:(\d+)m)?(?:(\d+)s)?", d or "")
    if not d or not m: sys.exit("durata non valida: %s" % d)
    h, mi, s = (int(x or 0) for x in m.groups()); return h * 3600 + mi * 60 + s
base = json.load(sys.stdin)
add = json.load(open(sys.argv[1]))
start, hold = sys.argv[2], sys.argv[3]
for name, sc in add.get("scenarios", {}).items():
    if name in base["scenarios"]: sys.exit("scenario %s presente sia nelle options generate sia in %s" % (name, sys.argv[1]))
    sc["startTime"] = start
    stages = sc.get("stages") or []
    if hold and stages:
        peak = max(s["target"] for s in stages)
        for i in range(1, len(stages)):
            if stages[i]["target"] == peak and stages[i - 1]["target"] == peak:
                stages[i]["duration"] = hold
    base["scenarios"][name] = sc
if "setupTimeout" in add and sec(add["setupTimeout"]) > sec(base["setupTimeout"]):
    base["setupTimeout"] = add["setupTimeout"]
print(json.dumps(base, indent=4))
' "$TYPES/$add_scenarios.json" "$add_start" "$add_hold"
}

env_value() { # ultimo valore di KEY tra env file e "--" ("--" vince)
  { grep -E "^$1=" "$env_file" || true; printf '%s\n' "${extra_env[@]+"${extra_env[@]}"}"; } \
    | { grep -E "^$1=" || true; } | tail -1 | cut -d= -f2- | tr -d '[:space:]"'"'"
}

cmd=${1:-}; shift || true
case "$cmd" in
  plan)
    parse_load "$@"
    if [ -n "$test_type" ]; then cat "$TYPES/$test_type.json"; else gen_options; fi
    ;;
  start)
    parse_load "$@"
    [ -n "$script" ] || die "serve --script src/<Script>.js (o K6_SCRIPT)"
    [ -f "$script" ] || die "script $script inesistente (percorso relativo alla radice del repo)"
    grep -q '__ENV.TEST_TYPE' "$script" \
      || die "$script non legge le options da $TYPES/\$TEST_TYPE.json: le options generate verrebbero ignorate"
    [ -n "$env_file" ] || die "serve --env-file <file> (o ENV_FILE)"
    [ -f "$env_file" ] || die "env file $env_file inesistente"
    if [ "$with_notif" == "true" ]; then
      for k in BASE_PATH API_KEY PA_TAX_ID; do
        [ -n "$(env_value "$k")" ] || die "--with-notifications richiede $k nell'env file o dopo '--'"
      done
    fi
    if [ -n "$test_type" ]; then
      [ -f "$TYPES/$test_type.json" ] || die "$TYPES/$test_type.json inesistente"
      opts=$(cat "$TYPES/$test_type.json")
      run=${name:-${prefix}_${test_type}_$(date +%d%m%Y_%H%M)}
    else
      opts=$(gen_options)
      if [ -n "$ramp" ]; then label="ramp${start_rate}to${ramp##*,}"; label=${label%%:*}rps
      elif [ -n "$rate" ]; then label="${rate}rps_${duration}"; else label="shared${vus}vu_${iterations}"; fi
      [ -n "$add_scenarios" ] && label="${label}_plus_${add_scenarios}"
      run=${name:-${prefix}_${label}_$(date +%d%m%Y_%H%M)}
    fi
    [ -e "$OUT/$run" ] && die "outputs/$run esiste gia'"
    ratio=
    if [ "$prof_ratio" == "true" ]; then
      ratio=$(env_value SEND_EVENT_RATIO)
      [ -n "$ratio" ] || die "SEND_EVENT_RATIO mancante: aggiungi '-- SEND_EVENT_RATIO=0.06' (quota eventi su notifiche reali)"
      awk -v r="$ratio" 'BEGIN { exit !(r ~ /^(0(\.[0-9]+)?|1(\.0+)?)$/) }' || die "SEND_EVENT_RATIO non valido: $ratio (atteso fra 0 e 1)"
      if awk -v r="$ratio" 'BEGIN { exit !(r > 0.06) }'; then
        echo "ATTENZIONE: SEND_EVENT_RATIO=$ratio, cioe' il $(awk -v r="$ratio" 'BEGIN{print r*100}')% degli eventi su notifiche REALI di TEST."
        read -r -p "Confermi? Scrivi 'si' per procedere: " ans < /dev/tty || ans=
        [ "$ans" == "si" ] || die "run annullata"
      fi
    fi
    mkdir -p "$OUT/$run"
    { grep -v '^TEST_TYPE=' "$env_file"; echo "TEST_TYPE=${test_type:-_run}"; printf '%s\n' "${extra_env[@]+"${extra_env[@]}"}"; } > "$OUT/.env_$run"
    # options effettive sempre salvate (anche con --test-type), per rilanciare la run identica
    echo "$opts" > "$OUT/$run/k6-options.json"
    # parametri della run, senza segreti (solo i KEY=VAL passati a mano e le variabili note non segrete)
    git_rev=$(git -c safe.directory="$PWD" rev-parse --short HEAD 2>/dev/null || echo "?")
    git -c safe.directory="$PWD" diff --quiet HEAD -- src run-test.sh local-start-docker.sh 2>/dev/null || git_rev="$git_rev+modifiche-locali"
    { echo "date=$(date -Is)"; echo "git=$git_rev"; echo "command=$0 start $*"
      echo "script=$script"; echo "env_file=$env_file"; echo "test_type=${test_type:-_run (generato)}"
      echo "add_scenarios=${add_scenarios:-}"; echo "thresholds=${thr_name:-tutte le richieste} p99<$p99 fail<$max_fail"
      [ -n "$ratio" ] && echo "SEND_EVENT_RATIO=$ratio"
      for k in WITH_PAYMENT WITH_GROUP RANDOM_ADDRESS ENV_NAME; do v=$(env_value "$k"); [ -n "$v" ] && echo "$k=$v"; done
      true; } > "$OUT/$run/run-params.txt"
    light=true; [ "$full_output" == "true" ] && light=false
    K6_SCRIPT=$script LIGHT_OUTPUT=$light CONTAINER_NAME=$(container_of "$run") \
      K6_OPTIONS_FILE=$([ -z "$test_type" ] && echo "$PWD/$OUT/$run/k6-options.json") REUSE_RUN_DIR=true \
      setsid nohup bash -c './local-start-docker.sh "$1" "$2" run; rm -f "$1"' _ "$OUT/.env_$run" "$run" \
      > "$OUT/.launcher_$run.log" 2>&1 < /dev/null &
    # setsid: la run sopravvive alla chiusura della sessione SSM; l'env temporaneo si cancella a fine run
    echo "Avviata run '$run' (script=$script, light=$light${ratio:+, SEND_EVENT_RATIO=$ratio})."
    echo "  log:   $0 logs $run      stato: $0 status $run      fine: $0 archive $run"
    ;;
  list)
    df -h --output=avail,pcent . | tail -1 | awk '{print "Spazio libero: "$1" (usato "$2")"}'
    for r in $(ls -1t "$OUT" 2>/dev/null); do
      st=finita; is_running "$r" && st=IN_CORSO
      [ -f "$OUT/$r/.archived" ] && st="$st,archiviata"
      printf "%-55s %8s  %s\n" "$r" "$(du -sh "$OUT/$r" | cut -f1)" "$st"
    done
    ;;
  status)
    run=${1:-$(last_run)}; [ -n "$run" ] || die "nessuna run"
    if is_running "$run"; then echo "Run $run: IN CORSO"; else echo "Run $run: non in esecuzione"; fi
    tail -5 "$OUT/.launcher_$run.log" 2>/dev/null || true
    tail -5 "$OUT/$run/console-output.txt" 2>/dev/null || true
    [ -f "$OUT/$run/summary.json" ] && echo "summary.json presente"
    ;;
  logs)
    run=${1:-$(last_run)}; tail -n 50 -F "$OUT/$run/console-output.txt"
    ;;
  stop)
    run=${1:-$(last_run)}; docker stop -t 60 "$(container_of "$run")"
    ;;
  archive)
    run=${1:-}; [ -n "$run" ] && [ -d "$OUT/$run" ] || die "uso: $0 archive <run> (vedi $0 list)"
    is_running "$run" && die "la run $run e' ancora in corso"
    cp -f "$OUT/.launcher_$run.log" "$OUT/$run/launcher.log" 2>/dev/null || true
    dest="$S3_ARCHIVE/$run.tgz"
    tmpd=$(mktemp -d "$OUT/.archive_$run.XXXX")
    size=$(du -sb "$OUT/$run" | cut -f1)   # limite superiore della dimensione compressa, per l'upload in streaming
    # tar in streaming: nessun file temporaneo sul disco dell'EC2; lo sha256 si calcola mentre si carica
    tar czf - -C "$OUT" "$run" \
      | tee >(aws s3 cp - "$dest" --expected-size "$size" --only-show-errors; echo $? > "$tmpd/s3rc") \
      | sha256sum | cut -d' ' -f1 > "$tmpd/sum"
    for _ in $(seq 1 3600); do [ -s "$tmpd/s3rc" ] && break; sleep 1; done
    [ "$(cat "$tmpd/s3rc" 2>/dev/null)" == "0" ] || { rm -rf "$tmpd"; die "upload su S3 fallito: NON cancello nulla"; }
    sum=$(cat "$tmpd/sum"); rm -rf "$tmpd"
    echo "$sum  $run.tgz" | aws s3 cp - "$S3_ARCHIVE/$run.tgz.sha256" --only-show-errors
    # verifica rileggendo l'oggetto in streaming (trasferimento S3 -> EC2 nella stessa regione, senza disco):
    # il checksum nativo di S3 su un upload multipart in streaming non e' confrontabile con lo sha256 del file
    remote=$(aws s3 cp "$dest" - | sha256sum | cut -d' ' -f1)
    [ "$remote" == "$sum" ] || die "sha256 non coincide dopo l'upload: NON cancello nulla"
    touch "$OUT/$run/.archived"
    echo "Archiviata e verificata: $dest (sha256 $sum)"
    read -r -p "Cancellare outputs/$run dall'EC2? [s/N] " ans < /dev/tty || ans=n
    if [ "$ans" == "s" ]; then rm -rf "${OUT:?}/$run" "$OUT/.launcher_$run.log"; echo "Cancellata."; fi
    ;;
  *)
    usage
    ;;
esac
