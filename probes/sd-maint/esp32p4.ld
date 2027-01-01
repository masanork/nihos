/* Standalone CPU0 all-SRAM layout for Tab5 USB-Serial/JTAG microSD maintenance
 * probe (matching proven probes/c6-sdio/esp32p4.ld). Leaves bootloader, NVS,
 * PHY and CPU1 ROM stack untouched. */
OUTPUT_ARCH(riscv)
ENTRY(nih_native_start)
MEMORY {
    ram (rwx) : ORIGIN = 0x4ff00000, LENGTH = 160K
    descriptor (r) : ORIGIN = 0x40000020, LENGTH = 256
    compatibility (r) : ORIGIN = 0x40010020, LENGTH = 4
    stack_ram (rw) : ORIGIN = 0x4ff60000, LENGTH = 48K
}
SECTIONS
{
    .flash.appdesc : { KEEP(*(.flash.appdesc)) } > descriptor
    .flash.rodata : { LONG(0x4e494853) } > compatibility
    .text : ALIGN(64) { KEEP(*(.text.start)) *(.text .text.*) } > ram
    .rodata : ALIGN(16) { *(.rodata .rodata.* .srodata .srodata.*) } > ram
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
    ASSERT(SIZEOF(.flash.appdesc) == 256, "invalid app descriptor")
    ASSERT(__bss_end <= ORIGIN(ram) + LENGTH(ram), "sd-maint SRAM overflow")
    ASSERT(__irq_stack0_top <= ORIGIN(stack_ram) + LENGTH(stack_ram), "sd-maint stack overflow")
}
PROVIDE(nih_rom_putc = 0x4fc00054);
PROVIDE(nih_rom_set_cpu1_entry = 0x4fc000a8);
PROVIDE(nih_rom_l2_line_size = 0x4fc003cc);
PROVIDE(nih_rom_l2_enable = 0x4fc00504);
PROVIDE(nih_rom_cache_invalidate = 0x4fc003e4);
PROVIDE(nih_rom_cache_writeback = 0x4fc003f4);
