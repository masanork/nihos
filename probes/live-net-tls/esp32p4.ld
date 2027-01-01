/* Standalone CPU0 2-segment XIP+SRAM layout for Tab5 live DNS/TLS 1.3 probe.
 * Stock ESP32-P4 bootloader requires <= 2 mapped Flash segments (rom_index < 2).
 * Using explicit PHDRS packs .flash.appdesc (exact 0x40000020) and 64-byte-aligned
 * .rodata into ONE mapped DROM PT_LOAD segment, and .flash.text into ONE IROM segment. */
OUTPUT_ARCH(riscv)
ENTRY(nih_native_start)
MEMORY {
    flash_drom (r) : ORIGIN = 0x40000020, LENGTH = 128K - 0x20
    flash_irom (rx) : ORIGIN = 0x40020020, LENGTH = 2M
    ram (rwx) : ORIGIN = 0x4ff00000, LENGTH = 320K
    stack_ram (rw) : ORIGIN = 0x4ff60000, LENGTH = 64K
}
PHDRS {
    drom PT_LOAD FLAGS(4);
    irom PT_LOAD FLAGS(5);
    ram_load PT_LOAD FLAGS(7);
}
SECTIONS
{
    .flash.appdesc 0x40000020 : {
        KEEP(*(.flash.appdesc))
    } > flash_drom :drom
    .flash.rodata : ALIGN(64) {
        *(.rodata .rodata.* .srodata .srodata.*)
    } > flash_drom :drom
    .flash.text : ALIGN(64) {
        *(.text .text.*)
    } > flash_irom :irom
    .text.boot : ALIGN(64) {
        KEEP(*(.text.start))
    } > ram :ram_load
    .data : ALIGN(16) {
        __global_pointer$ = . + 0x800;
        *(.data .data.* .sdata .sdata.*)
    } > ram :ram_load
    .bss (NOLOAD) : ALIGN(16) {
        __bss_start = .;
        *(.bss .bss.* .sbss .sbss.*) *(COMMON)
        . = ALIGN(16);
        __bss_end = .;
    } > ram :NONE
    .stacks (NOLOAD) : ALIGN(16) {
        __stack0_bottom = .; . += 49152; __stack0_top = .;
        __irq_stack0_bottom = .; . += 4096; __irq_stack0_top = .;
    } > stack_ram :NONE
    /DISCARD/ : { *(.eh_frame .eh_frame_hdr .comment .riscv.attributes) }
    ASSERT(ADDR(.flash.appdesc) == 0x40000020, "invalid app descriptor address")
    ASSERT(__bss_end <= ORIGIN(ram) + LENGTH(ram), "live-net-tls SRAM overflow")
    ASSERT(__irq_stack0_top <= ORIGIN(stack_ram) + LENGTH(stack_ram), "live-net-tls stack overflow")
}
PROVIDE(nih_rom_putc = 0x4fc00054);
PROVIDE(nih_rom_set_cpu1_entry = 0x4fc000a8);
PROVIDE(nih_rom_l2_line_size = 0x4fc003cc);
PROVIDE(nih_rom_l2_enable = 0x4fc00504);
PROVIDE(nih_rom_cache_invalidate = 0x4fc003e4);
PROVIDE(nih_rom_cache_writeback = 0x4fc003f4);
