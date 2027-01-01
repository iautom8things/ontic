if [[ -n "${__ontic_boot:-}" ]]; then
  if [[ "${SHELL##*/}" == bash* ]]; then
    __ontic_mark() { \builtin local s=$?; \builtin printf '\e]133;D;%s;aid=%s\a' "$s" "$__ontic_id"; \builtin return $s; }
    if ((BASH_VERSINFO[0] * 100 + BASH_VERSINFO[1] >= 501)) && [[ "${PROMPT_COMMAND@a}" == *a* ]]; then
      PROMPT_COMMAND=(__ontic_mark "${PROMPT_COMMAND[@]//"$__ontic_boot"/:}")
    else
      PROMPT_COMMAND=__ontic_mark$'\n'"${PROMPT_COMMAND//"$__ontic_boot"/:}"
    fi
    \builtin export -n PROMPT_COMMAND PS0 __ontic_id
  else
    PROMPT_COMMAND="${PROMPT_COMMAND//"$__ontic_boot"/:}"
    \builtin unset PS0 __ontic_id
  fi
  \builtin unset __ontic_boot
fi
