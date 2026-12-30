/* SPDX-License-Identifier: MIT
 * Position-independent Cortex-M85 linker script for third-party `.fwapp` v3 apps.
 * Keeps `.text` and `.rodata` contiguous inside the code segment so flat binary
 * extraction (`objcopy -O binary`) NEVER strips string literals or const tables.
 */

ENTRY(fwapp_main)

MEMORY {
    CODE (rx)  : ORIGIN = 0x22100000, LENGTH = 256K
    RAM  (rwx) : ORIGIN = 0x22140000, LENGTH = 256K
}

SECTIONS {
    .text : ALIGN(4) {
        KEEP(*(.text.fwapp_main))
        *(.text .text.*)
        *(.rodata .rodata.*)
        . = ALIGN(4);
    } > CODE

    .data : ALIGN(4) {
        *(.data .data.*)
        . = ALIGN(4);
    } > RAM AT > CODE

    .bss (NOLOAD) : ALIGN(4) {
        *(.bss .bss.*)
        *(COMMON)
        . = ALIGN(4);
    } > RAM

    /DISCARD/ : {
        *(.ARM.exidx* .ARM.extab* .comment .note*)
    }
}
