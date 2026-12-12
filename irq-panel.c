#define _POSIX_C_SOURCE 200809L
#include <SDL.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>
#include "reboot-ui.h"

enum { WIDTH=1024, HEIGHT=768 };

static enum reboot_key keyboard(SDL_Keycode key)
{
    switch (key) {
        case SDLK_UP: return UP;
        case SDLK_DOWN: return DOWN;
        case SDLK_LEFT: return LEFT;
        case SDLK_RIGHT: return RIGHT;
        case SDLK_RETURN: case SDLK_KP_ENTER: return OPEN;
        case SDLK_ESCAPE: case SDLK_BACKSPACE: return BACK;
        default: return NO_KEY;
    }
}

/* TG4040 TRIMUI Player1 exposes Xbox-style button positions.
 * Physical A (east) is raw button 1; physical B (south) is 0.
 * Same positional mapping as the existing tested Cassette Brick app.
 */
static enum reboot_key trimui_button(Uint8 b)
{
    return b == 1 ? OPEN : b == 0 ? BACK : NO_KEY;
}
static enum reboot_key hat(Uint8 value)
{
    if (value == SDL_HAT_UP) return UP;
    if (value == SDL_HAT_DOWN) return DOWN;
    if (value == SDL_HAT_LEFT) return LEFT;
    if (value == SDL_HAT_RIGHT) return RIGHT;
    return NO_KEY;
}
static enum reboot_key generic_button(Uint8 b)
{
    switch (b) {
        case SDL_CONTROLLER_BUTTON_A: return OPEN;
        case SDL_CONTROLLER_BUTTON_B: return BACK;
        case SDL_CONTROLLER_BUTTON_DPAD_UP: return UP;
        case SDL_CONTROLLER_BUTTON_DPAD_DOWN: return DOWN;
        case SDL_CONTROLLER_BUTTON_DPAD_LEFT: return LEFT;
        case SDL_CONTROLLER_BUTTON_DPAD_RIGHT: return RIGHT;
        default: return NO_KEY;
    }
}

int main(int argc, char **argv)
{
    bool history_smoke = argc==2 && !strcmp(argv[1],"--smoke-history");
    bool preview = argc==2 && !strcmp(argv[1],"--preview");
    bool smoke = history_smoke || preview || (argc==2 && !strcmp(argv[1],"--smoke"));
    if (argc!=1 && !smoke) return 2;
    if (SDL_Init(smoke ? 0 : SDL_INIT_VIDEO | SDL_INIT_JOYSTICK | SDL_INIT_GAMECONTROLLER)) {
        fprintf(stderr,"SDL init: %s\n",SDL_GetError()); return 3;
    }
    SDL_Window *window=NULL;
    SDL_Surface *canvas=NULL;
    SDL_Renderer *renderer=NULL;
    SDL_Joystick *raw=NULL;
    SDL_GameController *generic=NULL;
    RebootUI *ui=NULL;
    SDL_JoystickID input_id=-1;
    Uint8 last_hat=SDL_HAT_CENTERED;
    int status=3;
    if (smoke) {
        canvas=SDL_CreateRGBSurfaceWithFormat(0,WIDTH,HEIGHT,32,SDL_PIXELFORMAT_ARGB8888);
        if (canvas) renderer=SDL_CreateSoftwareRenderer(canvas);
    } else {
        window=SDL_CreateWindow("SafeOff",SDL_WINDOWPOS_UNDEFINED,SDL_WINDOWPOS_UNDEFINED,
                                WIDTH,HEIGHT,SDL_WINDOW_FULLSCREEN_DESKTOP);
        if (!window) goto done;
        renderer=SDL_CreateRenderer(window,-1,SDL_RENDERER_ACCELERATED|SDL_RENDERER_PRESENTVSYNC);
        if (!renderer) renderer=SDL_CreateRenderer(window,-1,SDL_RENDERER_SOFTWARE);
    }
    if (!renderer || SDL_RenderSetLogicalSize(renderer,WIDTH,HEIGHT)) goto done;
    ui=reboot_ui_create(renderer);
    if (!ui) goto done;
    if (smoke) {
        if (trimui_button(1)!=OPEN || trimui_button(0)!=BACK ||
            trimui_button(6)!=NO_KEY || trimui_button(7)!=NO_KEY ||
            hat(SDL_HAT_UP)!=UP || hat(SDL_HAT_DOWN)!=DOWN ||
            hat(SDL_HAT_CENTERED)!=NO_KEY || keyboard(SDLK_RETURN)!=OPEN ||
            keyboard(SDLK_ESCAPE)!=BACK) goto done;
        if (history_smoke) {
            if (reboot_ui_smoke(ui)) goto done;
            puts("IRQ_HISTORY_SMOKE_OK");
        } else {
            if (reboot_ui_smoke_menu(ui,canvas,preview)) goto done;
            puts("IRQ_PANEL_SMOKE_OK");
            puts("IRQ_UI_NAVIGATION_AND_CONFIRMATION_PASS");
        }
        status=0;
        goto done;
    }
    reboot_ui_card_on_open(ui);
    /* Prefer the known internal pad; do not consume raw and controller events twice. */
    for (int i=0;i<SDL_NumJoysticks() && !raw;i++) {
        const char *name=SDL_JoystickNameForIndex(i);
        if ((SDL_JoystickGetDeviceVendor(i)==0x045e && SDL_JoystickGetDeviceProduct(i)==0x028e) ||
            (name && !strcmp(name,"TRIMUI Player1"))) raw=SDL_JoystickOpen(i);
    }
    if (raw) {
        input_id=SDL_JoystickInstanceID(raw);
        last_hat=SDL_JoystickGetHat(raw,0);
    } else {
        for (int i=0;i<SDL_NumJoysticks() && !generic;i++)
            if (SDL_IsGameController(i)) generic=SDL_GameControllerOpen(i);
        if (generic) input_id=SDL_JoystickInstanceID(SDL_GameControllerGetJoystick(generic));
    }
    bool redraw=true;
    for (;;) {
        if (reboot_ui_poll(ui)) redraw=true;
        if (reboot_ui_shutdown_requested(ui)) {reboot_ui_perform_shutdown(ui);redraw=true;}
        if (redraw) {
            if (reboot_ui_draw(ui)) goto done;
            redraw=false;
        }
        SDL_Event e;
        bool busy=reboot_ui_busy(ui);
        if (!SDL_WaitEventTimeout(&e,reboot_ui_wait_ms(ui))) continue;
        if (e.type==SDL_WINDOWEVENT && e.window.event==SDL_WINDOWEVENT_EXPOSED) redraw=true;
        /* Consume and discard input while the transaction owns the UI. */
        if (busy || reboot_ui_power_locked(ui)) continue;
        if (e.type==SDL_QUIT) break;
        enum reboot_key key=NO_KEY;
        if (e.type==SDL_KEYDOWN && !e.key.repeat) key=keyboard(e.key.keysym.sym);
        else if (raw && e.type==SDL_JOYBUTTONDOWN && e.jbutton.which==input_id)
            key=trimui_button(e.jbutton.button);
        else if (raw && e.type==SDL_JOYHATMOTION && e.jhat.which==input_id && e.jhat.hat==0) {
            if (last_hat!=e.jhat.value) key=hat(e.jhat.value);
            last_hat=e.jhat.value;
        } else if (generic && e.type==SDL_CONTROLLERBUTTONDOWN && e.cbutton.which==input_id)
            key=generic_button(e.cbutton.button);
        if (key==NO_KEY) continue;
        if (!reboot_ui_key(ui,key)) {
            if (key==BACK) break;
            continue;
        }
        if (reboot_ui_exit_requested(ui)) break;
        if (reboot_ui_shutdown_requested(ui)) reboot_ui_perform_shutdown(ui);
        redraw=true;
    }
    status=0;
done:
    if (status && status!=42) fprintf(stderr,"IRQ UI: %s\n",SDL_GetError());
    reboot_ui_destroy(ui);
    if (generic) SDL_GameControllerClose(generic);
    if (raw) SDL_JoystickClose(raw);
    if (renderer) SDL_DestroyRenderer(renderer);
    if (canvas) SDL_FreeSurface(canvas);
    if (window) SDL_DestroyWindow(window);
    SDL_Quit();
    return status;
}
