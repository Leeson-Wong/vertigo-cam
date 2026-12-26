#pragma once
#include "stabilizer.h"

namespace tracking {
// Caller owns both files and must keep them open for the entire operation.
int processClip(int input, int output, Mark mark);
}
