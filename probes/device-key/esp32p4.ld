/* Standalone CPU0 SRAM layout for P-256 device-key qualification probe.
 * Internal SRAM only; leaves bootloader and CPU1 ROM stack untouched. */
OUTPUT_ARCH(riscv)
ENTRY(nih_native_start)
MEMORY {
    ram (rwx) : ORIGIN = 0x4ff00000, LENGTH = 192K
    descriptor (r) : ORIGIN = 0x40000020, LENGTH = 256
    compatibility (r) : ORIGIN = 0x40010020, LENGTH = 4
}
SECTIONS
{
    .flash.appdesc : { KEEP(*(.flash.appdesc)) } > descriptor
    /* The stock P4 second-stage loader requires two mapped segments. */
    .flash.rodata : { LONG(0x4e494853) } > compatibility
    .text : ALIGN(64) { KEEP(*(.text.start)) *(.text .text.* .iram1 .iram1.*) } > ram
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
        __stack0_bottom = .; . += 24576; __stack0_top = .;
        __irq_stack0_bottom = .; . += 4096; __irq_stack0_top = .;
    } > ram
    /DISCARD/ : { *(.eh_frame .eh_frame_hdr .comment .riscv.attributes) }
    ASSERT(SIZEOF(.flash.appdesc) == 256, "invalid app descriptor")
    ASSERT(__irq_stack0_top <= ORIGIN(ram) + LENGTH(ram), "device-key SRAM overflow")
}
PROVIDE(nih_rom_putc = 0x4fc00054);
PROVIDE(nih_rom_set_cpu1_entry = 0x4fc000a8);
