#!/bin/sh

set -eu

: "${CHANGE_VERBOSE:=0}"

# Use %U:%G:%A:%Y if ctime is not supported
: "${CHANGE_METADATA:="%Z"}"

usage() {
  # This uses the comments behind the options to show the help. Not extremly
  # correct, but effective and simple.
  echo "$0 recursively compute directory signatures" && \
    head -30 "$0" |
    grep "[[:space:]].) #" |
    sed 's/#//' |
    sed -r 's/([a-z-])\)/-\1/'
  printf \\nEnvironment:\\n
  set | grep '^CHANGE_' | sed 's/^CHANGE_/    CHANGE_/g'
  exit "${1:-0}"
}

while getopts "m:vh-" opt; do
  case "$opt" in
    m) # How to compute file metadata, default is %Z (ctime), run change.sh compute
      CHANGE_METADATA="$OPTARG";;
    -) # End of options, everything after are commands and args
      break;;
    v) # Turn on verbosity, will otherwise log on errors/warnings only
      CHANGE_VERBOSE=$(( CHANGE_VERBOSE + 1 ));;
    h) # Print help and exit
      usage;;
    ?)
      usage 1;;
  esac
done
shift $((OPTIND-1))

# PML: Poor Man's Logging
_log() {
    printf '[%s] [%s] [%s] %s\n' \
      "$(basename "$0")" \
      "${2:-LOG}" \
      "$(date +'%Y%m%d-%H%M%S')" \
      "${1:-}" \
      >&2
}
# shellcheck disable=SC2015 # We are fine, this is just to never fail
trace() { [ "$CHANGE_VERBOSE" -ge "2" ] && _log "$1" DBG || true ; }
# shellcheck disable=SC2015 # We are fine, this is just to never fail
verbose() { [ "$CHANGE_VERBOSE" -ge "1" ] && _log "$1" NFO || true ; }
warn() { _log "$1" WRN; }
error() { _log "$1" ERR && exit 1; }


ctime_support() {
  if [ -f "$1" ]; then
    _tgt=$(dirname "$1")
  else
    _tgt=$1
  fi

  _test=$(mktemp -p "$_tgt" .ctime-XXXXXX)
  _before=$(stat -c %Z "$_test")
  sleep 1
  chmod a+x "$_test"
  _after=$(stat -c %Z "$_test")
  rm -f "$_test"
  [ "$_before" != "$_after" ]
}

check_find_args() {
  if [ "$#" -eq 0 ]; then
    return
  fi

  # Verify first argument looks like a find option
  case "$1" in
    -*)
      ;;
    "(")
      ;;
    "!")
      ;;
    *)
      error "Invalid find option: $1"
      ;;
  esac

  # Verify find options
  for opt; do
    case "$opt" in
      -print*|-exec|-ok|-delete|-quit)
        error "$opt is not allowed as a find action"
        ;;
    esac
  done
}

signature() {
  # Pickup path the directory, scream on error
  _dir=$1
  if ! [ -d "$_dir" ]; then
    error "Not a directory: $_dir"
  fi
  shift

  check_find_args "$@"

  # Generate a unique file list, recursively.
  find -L "$_dir" "$@" -exec stat -L -c "%n:%s:%F:${CHANGE_METADATA}" {} \; | sort
}

generate_dirsum() {
  sumbin=$1
  shift
  signature "$@" | "$sumbin" | awk '{print $1}'
}

generate_sums() {
  sumbin=$1
  if [ "$#" -lt 2 ]; then
    paths=.
    shift 1
  else
    paths=$2
    shift 2
  fi

  if [ -z "$paths" ] || [ "$paths" = "-" ]; then
    while IFS= read -r path; do
      generate_dirsum "$sumbin" "$path" "$@"
    done
  elif [ -f "$paths" ]; then
    while IFS= read -r path; do
      generate_dirsum "$sumbin" "$path" "$@"
    done <"$paths"
  elif [ -d "$paths" ]; then
    generate_dirsum "$sumbin" "$paths" "$@"
  else
    error "$2 is not a file, nor a dir!"
  fi
}

generate_sigs() {
  if [ "$#" -eq 0 ]; then
    paths=.
  else
    paths=$1
    shift
  fi

  if [ -z "$paths" ] || [ "$paths" = "-" ]; then
    while IFS= read -r path; do
      signature "$path" "$@"
    done
  elif [ -f "$paths" ]; then
    while IFS= read -r path; do
      signature "$path" "$@"
    done <"$paths"
  elif [ -d "$paths" ]; then
    signature "$paths" "$@"
  else
    error "$1 is not a file, nor a dir!"
  fi
}


trigger() {
  if [ "$#" -lt 2 ]; then
    printf %s\\n "$1" >> "$CHANGE_UPDATE"
    warn "Skipping malformed line: '$line'"
    return 1
  else
    if ! [ -d "$1" ]; then
      printf %s\\n "$*" >> "$CHANGE_UPDATE"
      warn "Skipping non-directory: '$1'"
      return 1
    else
      _oldsig=$2
      _newsig=$(generate_dirsum sha256sum "$2")
      printf "%s %s" "$1" "$_newsig" >> "$CHANGE_UPDATE"
      if [ "$_oldsig" != "$_newsig" ]; then
        if [ "$#" = 2 ]; then
          printf %s\\n "$1"
        elif [ "$#" -ge 3 ]; then
          shift 2
          printf "%s" "$*" >> "$CHANGE_UPDATE"
          "$@" "$2"
        fi
      else
        shift 2
        printf "%s" "$*" >> "$CHANGE_UPDATE"
        trace "Unchanged: $1"
      fi
      printf \\n >> "$CHANGE_UPDATE"
    fi
  fi

}


detect() {
  if [ -f "$1" ]; then
    verbose "Detecting changes in dirs pointed by $1"
    CHANGE_UPDATE=$(mktemp)
    while read -r line; do
      # Skip empty lines and lines that start with a hashmark (#).
      # The 'case' statement is a portable and efficient way to do this.
      case "$line" in
        "" | \#*)
          printf %s\\n "$line" >> "$CHANGE_UPDATE"
          continue
          ;;
      esac

      # Use 'read' on the current line to leverage its robust parsing of quoted strings.
      # The '-r' option prevents backslash interpretation.
      # The 'set --' command is a useful trick to assign the parsed fields to positional parameters ($1, $2, $3).
      set -- $line
      trigger "$@" || true
    done < "$1"
    mv "$CHANGE_UPDATE" "$1"
    rm -f "$CHANGE_UPDATE"
  else
    error "$1 is not a file!"
  fi
}


main() {
  case "$1" in
    compute)
      shift
      if [ "$#" -eq 0 ]; then
        error "compute needs at least one path"
      fi
      for path; do
        if ctime_support "$path"; then
          CHANGE_METADATA="%Z"
        else
          CHANGE_METADATA="%U:%G:%A:%Y"
        fi
        printf "%s\n" "$CHANGE_METADATA"
      done
      ;;
    sha256 | sha512 | md5)
      _sum=$1
      shift
      generate_sums "${_sum}sum" "$@"
      ;;
    sig*)
      shift
      generate_sigs "$@"
      ;;
    detect)
      if [ "$#" -eq 0 ]; then
        error "detect needs at least one path"
      fi
      shift
      for path; do
        detect "$path"
      done
      ;;
    *)
      error "Invalid command: $1"
      ;;
  esac
}

if [ "$#" -eq 0 ]; then
  generate_dirsum sha256sum .
elif [ -d "$1" ] || [ -f "$1" ] || [ "$1" = "-" ]; then
  generate_sums sha256sum "$@"
else
  main "$@"
fi
