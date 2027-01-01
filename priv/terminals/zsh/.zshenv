# Ontic starts zsh with this folder as ZDOTDIR, so this is read first. It puts ZDOTDIR back, reads
# the owner's own .zshenv, and zsh takes every other file from where it always does. What follows
# their file holds with any option and alias they set there.
if [[ -n "${__ontic_zdotdir+x}" ]]; then \builtin export ZDOTDIR="$__ontic_zdotdir"; else \builtin unset ZDOTDIR; fi
\builtin unset __ontic_zdotdir
# In no function, since what it declares would be gone with that.
if [[ -r "${ZDOTDIR-$HOME}/.zshenv" ]]; then \builtin source -- "${ZDOTDIR-$HOME}/.zshenv"; fi
if [[ -o interactive && -n "${__ontic_id-}" ]]; then
  \builtin typeset -g +x __ontic_id
  # When a command starts and when it ends (Ontic.Terminals.ShellMarks).
  __ontic_ended() { \builtin local s=$?; \builtin printf '\e]133;D;%s;aid=%s\a' "$s" "$__ontic_id"; \builtin return $s }
  __ontic_starts() { \builtin printf '\e]133;C;aid=%s\a' "$__ontic_id" }
  \builtin typeset -ga precmd_functions preexec_functions
  precmd_functions=(__ontic_ended "${precmd_functions[@]}")
  preexec_functions+=(__ontic_starts)
else
  \builtin unset __ontic_id
fi
