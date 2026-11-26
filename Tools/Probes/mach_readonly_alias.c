/* Self-authored host check for shared alias coherence and source permissions. */
#include "../../Engine/Madeira/build/ntdll-unix/airmai_write_alias.h"
#include <stdio.h>

int main(void)
{
    mach_vm_address_t page = 0, region;
    mach_vm_size_t length = vm_page_size, region_size;
    mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t object = MACH_PORT_NULL;
    vm_region_basic_info_data_64_t info;
    uint64_t value = UINT64_C(0x12345678abcdef01);
    uint32_t small = 0x1234abcd;
    if (mach_vm_allocate(mach_task_self(), &page, length, VM_FLAGS_ANYWHERE)) return 1;
    memset((void *)(uintptr_t)page, 0x5a, length);
    if (airmai_write_readonly_alias(page + 48, &value, 8) != KERN_PROTECTION_FAILURE) return 2;
    if (mach_vm_protect(mach_task_self(), page, length, FALSE, VM_PROT_READ)) return 3;
    if (airmai_write_readonly_alias(page + 48, &value, 8) ||
        airmai_write_readonly_alias(page + 72, &small, 4)) return 4;
    if (memcmp((void *)(uintptr_t)(page + 48), &value, 8) ||
        memcmp((void *)(uintptr_t)(page + 72), &small, 4)) return 5;
    for (unsigned i = 0; i < length; ++i)
        if (!(i >= 48 && i < 56) && !(i >= 72 && i < 76) && ((uint8_t *)(uintptr_t)page)[i] != 0x5a) return 6;
    if (airmai_write_readonly_alias(page + length - 4, &value, 8) != KERN_INVALID_ARGUMENT) return 7;
    region = page;
    if (mach_vm_region(mach_task_self(), &region, &region_size, VM_REGION_BASIC_INFO_64,
                       (vm_region_info_t)&info, &count, &object) || info.protection != VM_PROT_READ) return 8;
    if (object != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), object);
    mach_vm_deallocate(mach_task_self(), page, length);
    puts("PASS: 4/8-byte alias writes coherent; original stays read-only; other bytes intact; unsafe requests rejected.");
    return 0;
}
