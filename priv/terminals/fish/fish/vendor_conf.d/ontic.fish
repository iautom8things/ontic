# Ontic puts this folder before the others of XDG_DATA_DIRS. First it leaves no trace of that.
if set -q __ontic_xdg
    set -l ours (string replace -r '/vendor_conf\.d/[^/]*$' '' -- (status filename))
    set -l others (string replace -- (string replace -r '/fish$' '' -- $ours): '' "$XDG_DATA_DIRS")
    if test -z "$__ontic_xdg" -a "$others" = /usr/local/share:/usr/share
        set -eg XDG_DATA_DIRS
    else
        set -gx XDG_DATA_DIRS $others
    end
    for list in __fish_vendor_{completions,conf,functions}dirs fish_{complete,function}_path
        set -q $list; and set -g $list (string match -v -- "$ours/*" $$list)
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
