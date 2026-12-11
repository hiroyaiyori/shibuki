#include "GridFixture.h"
#include <stdlib.h>
#include <string.h>

// Supply selection replies from a 24×12 viewport. A query with incorrect
// endpoints fails, including a query that cuts through a double-width glyph.
static uint16_t leading, row, width;
static char *text[3];

void grid_fixture_set(uint16_t x, uint16_t y, uint16_t glyph_width,
                      const char *glyph, const char *before, const char *after) {
    leading = x;
    row = y;
    width = glyph_width;
    const char *values[] = {glyph, before, after};
    for (int i = 0; i < 3; i++) {
        free(text[i]);
        text[i] = strdup(values[i]);
    }
}

bool ghostty_surface_grid_metrics(ghostty_surface_t surface, ghostty_surface_grid_metrics_s *grid) {
    *grid = (ghostty_surface_grid_metrics_s){.columns = 24, .rows = 12,
        .cell_width = 8, .cell_height = 16, .padding_left = 5, .padding_top = 3};
    return true;
}

bool ghostty_surface_resolve_viewport_cell(ghostty_surface_t surface, uint16_t x, uint16_t y,
                                          uint16_t *left, uint16_t *top, uint16_t *wide) {
    if (y != row || x < leading || x >= leading + width) return false;
    *left = leading;
    *top = row;
    *wide = width;
    return true;
}

static bool at(ghostty_point_s p, uint16_t x, uint16_t y) {
    return p.tag == GHOSTTY_POINT_VIEWPORT && p.coord == GHOSTTY_POINT_COORD_EXACT && p.x == x && p.y == y;
}

bool ghostty_surface_read_text(ghostty_surface_t surface, ghostty_selection_s sel, ghostty_text_s *out) {
    const bool start = at(sel.top_left, leading, row);
    const bool end = at(sel.bottom_right, leading + width - 1, row);
    const char *reply;
    if (sel.rectangle) return false;
    if (start && end) reply = text[0];
    else if (at(sel.top_left, 0, 0) && end) reply = text[1];
    else if (start && at(sel.bottom_right, 23, 11)) reply = text[2];
    else return false;
    *out = (ghostty_text_s){.text = reply, .text_len = strlen(reply)};
    return true;
}

void ghostty_surface_free_text(ghostty_surface_t surface, ghostty_text_s *text) {}
