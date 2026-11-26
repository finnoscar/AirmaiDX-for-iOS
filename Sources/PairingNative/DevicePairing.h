// SPDX-License-Identifier: GPL-3.0-or-later
#ifndef AIRMAI_DEVICE_PAIRING_H
#define AIRMAI_DEVICE_PAIRING_H
#include <stdint.h>
#include <stddef.h>

typedef struct AirmaiRPPairing AirmaiRPPairing;
AirmaiRPPairing *airmai_rppairing_new(const char *name, char **error);
uint16_t airmai_rppairing_port(const AirmaiRPPairing *session);
const char *airmai_rppairing_service_name(const AirmaiRPPairing *session);
size_t airmai_rppairing_txt_count(const AirmaiRPPairing *session);
const char *airmai_rppairing_txt_key(const AirmaiRPPairing *session, size_t index);
const char *airmai_rppairing_txt_value(const AirmaiRPPairing *session, size_t index);
int32_t airmai_rppairing_accept(const AirmaiRPPairing *session,
    void (*pin)(const char *, void *), void *context,
    uint8_t **bytes, size_t *length, char **device, char **error);
void airmai_rppairing_cancel(const AirmaiRPPairing *session);
void airmai_rppairing_free(AirmaiRPPairing *session);
void airmai_rppairing_bytes_free(uint8_t *bytes, size_t length);
void airmai_rppairing_string_free(char *string);

#endif
