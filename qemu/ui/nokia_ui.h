/* The library form of the nokia-c5 machine, see ui/nokia_ui.c. SPDX-License-Identifier: GPL-2.0-or-later */
#ifndef UI_NOKIA_UI_H
#define UI_NOKIA_UI_H

#include "ui/nokia_engine_api.h"        /* ios/Engine/nokia_engine_api.h */

extern NokiaEngineHooks nokia_hooks;
void nokia_error_text(const char *text);

#endif
