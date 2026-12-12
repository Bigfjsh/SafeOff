#ifndef REBOOT_UI_H
#define REBOOT_UI_H

#include <SDL.h>
#include <stdbool.h>

enum reboot_key { NO_KEY, LEFT, RIGHT, UP, DOWN, OPEN, BACK };

typedef struct reboot_ui RebootUI;

RebootUI *reboot_ui_create(SDL_Renderer *renderer);
void reboot_ui_card_on_open(RebootUI *ui);
void reboot_ui_destroy(RebootUI *ui);
bool reboot_ui_active(const RebootUI *ui);
bool reboot_ui_shutdown_requested(const RebootUI *ui);
bool reboot_ui_exit_requested(const RebootUI *ui);
bool reboot_ui_power_locked(const RebootUI *ui);
bool reboot_ui_busy(const RebootUI *ui);
bool reboot_ui_poll(RebootUI *ui);
int reboot_ui_wait_ms(const RebootUI *ui);
void reboot_ui_perform_shutdown(RebootUI *ui);
bool reboot_ui_key(RebootUI *ui, enum reboot_key key);
int reboot_ui_draw(RebootUI *ui);
int reboot_ui_smoke(RebootUI *ui);
int reboot_ui_smoke_menu(RebootUI *ui,SDL_Surface *canvas,bool preview);

#endif
