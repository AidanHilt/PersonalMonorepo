# arrow-select

Minimal single-choice picker: up and down move a highlight over a list of
candidates, Enter confirms, the chosen candidate is the only thing printed on
stdout.

## Usage

```sh
#include arrow-select

chosen="$(arrow_select 'Pick an image:' "${candidates[@]}")"
```

`arrow_select <prompt> <candidate>...` draws the prompt and one line per
candidate on stderr, wraps the highlight at both ends of the list, and prints
exactly the selected candidate on stdout. Nothing else is ever written to
stdout, so the caller can capture the selection directly.

Exit status:

- `0` — selection printed on stdout.
- `1` — no candidates were passed, so there is nothing to choose from.
- `2` — stdin is not a terminal (nothing is drawn, stdout stays empty), or the
  input ends before Enter.

Every other key is ignored, including the escape sequences a terminal sends
for them.

## Limitations

- Needs an interactive terminal on stdin; there is no piped-input mode.
- Keeps no terminal state: it never enables raw mode or restores termios, so
  unusual input is left to the terminal.
- A redraw moves the cursor up by the prompt line plus one line per candidate,
  so the menu has to be the last thing written to the screen.
- Bash only (`read -rsn1 -t`), so a POSIX `sh` script cannot include it.
- `test.sh` runs without a pty, so it covers key decoding, highlight movement,
  rendering and the failure paths but not the live interactive loop.
