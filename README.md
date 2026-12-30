### mac-utils

This repository contains simple utility scripts to automate various tasks on macOS using cronjobs or macOS automation tools.
#### Scripts
1. **`download_cleaner`**  
   Organizes the `Downloads` folder by moving files into subfolders based on their file extensions.
   
2. **`lang_switch`** 
   Switches the input source (keyboard language) without showing a pop-up. 
   Easily customizable to include additional languages by modifying the code.
3. **`stay-awake`**
   A menu bar app that keeps the Mac from sleeping when idle and turns the screen brightness down to zero instead.
   It can also lock the screen at the same time ("Lock When Idle" in the menu); background work keeps running.
   Run `stay-awake/install.sh` to install it, then use the menu bar icon or `stayawake status|enable|disable`.
