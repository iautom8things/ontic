# Ontic puts this folder before the others of XDG_DATA_DIRS. First that goes back to what it was.
if set -q __ontic_xdg
    if test -n "$__ontic_xdg"
        set -gx XDG_DATA_DIRS $__ontic_xdg
    else
        set -eg XDG_DATA_DIRS
    end
    set -eg __ontic_xdg
end
if set -q __ontic_id
    set -l id $__ontic_id
    set -eg __ontic_id
    if status is-interactive
        # When a command starts and when it ends (Ontic.Terminals.ShellMarks).
        set -g __ontic_mark $id
        function __ontic_starts --on-event fish_preexec
            printf '\e]133;C;aid=%s\a' $__ontic_mark
        end
        function __ontic_ended --on-event fish_postexec
            printf '\e]133;D;%s;aid=%s\a' $status $__ontic_mark
        end
    end
end
