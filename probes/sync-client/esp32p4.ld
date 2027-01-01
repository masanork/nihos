/* Standalone CPU0 XIP+SRAM layout for Tab5 DNS / X.509 / NIHOS-SYNC-1 probe.
 * Large X.509/P-256 code lives in mapped Flash; TrustStore/Client buffers live
 * in internal SRAM .bss. Leaves bootloader and CPU1 ROM stack untouched. */
OUTPUT_ARCH(riscv)
ENTRY(nih_native_start)
MEMORY {
    flash_drom (r) : ORIGIN = 0x40000020, LENGTH = 64K - 0x20
    flash_irom (rx) : ORIGIN = 0x40010020, LENGTH = 2M
    ram (rwx) : ORIGIN = 0x4ff00000, LENGTH = 160K
    stack_ram (rw) : ORIGIN = 0x4ff60000, LENGTH = 48K
}
SECTIONS
{
    .flash.rodata : {
        KEEP(*(.flash.appdesc))
        . = ALIGN(16);
        *(.rodata .rodata.* .srodata .srodata.*)
    } > flash_drom
    .flash.text : ALIGN(64) {
        *(.text .text.*)
    } > flash_irom
    .text.boot : ALIGN(64) {
        KEEP(*(.text.start))
    } > ram
    .data : ALIGN(16) {
        __global_pointer$ = . + 0x800;
        *(.data .data.* .sdata .sdata.*)
    } > ram
    .bss (NOLOAD) : ALIGN(16) {
        __bss_start = .;
        *(.bss .bss.* .sbss .sbss.*) *(COMMON)
        . = ALIGN(16);
        __bss_end = .;
    } > ram
    .stacks (NOLOAD) : ALIGN(16) {
        __stack0_bottom = .; . += 32768; __stack0_top = .;
        __irq_stack0_bottom = .; . += 4096; __irq_stack0_top = .;
    } > stack_ram
    /DISCARD/ : { *(.eh_frame .eh_frame_hdr .comment .riscv.attributes) }
    ASSERT(ADDR(.flash.rodata) == 0x40000020, "invalid app descriptor address")
    ASSERT(__bss_end <= ORIGIN(ram) + LENGTH(ram), "sync probe SRAM overflow")
    ASSERT(__irq_stack0_top <= ORIGIN(stack_ram) + LENGTH(stack_ram), "sync probe stack overflow")
}
PROVIDE(nih_rom_putc = 0x4fc00054);
PROVIDE(nih_rom_set_cpu1_entry = 0x4fc000a8);
