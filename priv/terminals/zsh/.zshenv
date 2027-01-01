# Ontic starts zsh with this folder as ZDOTDIR, so this is read first. It puts ZDOTDIR back, reads
# the owner's own .zshenv, and zsh takes every other file from where it always does.
if [[ -n "${__ontic_zdotdir+x}" ]]; then export ZDOTDIR="$__ontic_zdotdir"; else unset ZDOTDIR; fi
unset __ontic_zdotdir
() { local f="${ZDOTDIR-$HOME}/.zshenv"; [[ ! -r $f ]] || builtin source -- "$f"; }
if [[ -o interactive && -n "$__ontic_id" ]]; then
  typeset +x -g __ontic_id
  # When a command starts and when it ends (Ontic.Terminals.ShellMarks).
  __ontic_ended() { local s=$?; builtin printf '\e]133;D;%s;aid=%s\a' $s $__ontic_id; return $s }
  __ontic_starts() { builtin printf '\e]133;C;aid=%s\a' $__ontic_id }
  typeset -ga precmd_functions preexec_functions
  precmd_functions=(__ontic_ended $precmd_functions)
  preexec_functions+=(__ontic_starts)
fi
