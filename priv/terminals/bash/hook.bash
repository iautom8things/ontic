if [ -n "${__ontic_boot:-}" ]; then
  if [[ ${SHELL##*/} == bash* ]]; then
    __ontic_mark() { local s=$?; builtin printf '\e]133;D;%s;aid=%s\a' "$s" "$__ontic_id"; return $s; }
    __ontic_keep=()
    for __ontic_p in "${PROMPT_COMMAND[@]}"; do __ontic_keep+=("${__ontic_p//"$__ontic_boot"/:}"); done
    if ((BASH_VERSINFO[0] * 100 + BASH_VERSINFO[1] >= 501)); then
      PROMPT_COMMAND=(__ontic_mark "${__ontic_keep[@]}")
    else
      PROMPT_COMMAND=__ontic_mark
      for __ontic_p in "${__ontic_keep[@]}"; do PROMPT_COMMAND+=$'\n'"$__ontic_p"; done
    fi
    export -n PROMPT_COMMAND PS0 __ontic_id
  else
    PROMPT_COMMAND="${PROMPT_COMMAND//"$__ontic_boot"/:}"
    unset PS0 __ontic_id
  fi
  unset __ontic_boot __ontic_keep __ontic_p
fi
