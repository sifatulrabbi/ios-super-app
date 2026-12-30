# /etc/profile resets PATH for the login shells that tmux starts, so the home folder's programs are added here.
PATH="$HOME/.local/bin:$HOME/.npm-global/bin:$PATH"
# Save each command at once: the shell is killed when the container stops, so it never saves its history on exit.
PROMPT_COMMAND='history -a'
