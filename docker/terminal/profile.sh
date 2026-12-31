# /etc/profile resets PATH for the login shells that tmux starts, so the home folder's programs are added here.
PATH="$HOME/.local/bin:$HOME/.npm-global/bin:$PATH"
# Save the history before each prompt, not only on exit: the shell is killed when the container stops. A command
# that is still running then is not saved.
PROMPT_COMMAND='history -a'
