#!/bin/sh
# Manual visual check for bidi/RTL rendering. Run inside Ghostty:
#   sh test/rtl/persian.sh
# Each line names what to look for; compare with `bidi = false`.
printf '1 ZWNJ:        می‌شود  کیف‌پول  نمی‌دانم\n'
printf '2 lam-alef:    سلام  لا  لأ  لإ  لآ\n'
printf '3 Persian:     پ چ ژ گ  —  پدر چای ژاله گل\n'
printf '4 mixed:       سلام دنیا — test 123\n'
printf '5 numbers:     ۱۲۳۴ و 5678 و ١٢٣\n'
printf '6 style:       عل\033[7mی\033[0mکم  (inverse mid-word, must stay joined)\n'
printf '7 colour:      \033[31mقرمز\033[0m \033[32mسبز\033[0m \033[1mپررنگ\033[0m\n'
printf '8 ASCII:       The quick brown fox -> != >= 0x1F (unchanged)\n'
printf '╭──────────────┬──────────────╮\n'
printf '│ نام          │ مقدار        │\n'
printf '│ سلام دنیا    │ test 42      │\n'
printf '╰──────────────┴──────────────╯\n'
printf '9 panes:       سمت چپ │ سمت راست   (must not swap across │)\n'
