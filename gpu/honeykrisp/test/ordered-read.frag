// SPDX-License-Identifier: GPL-2.0-only
#version 450
layout(input_attachment_index = 0, set = 0, binding = 0) uniform subpassInput c;
layout(location = 0) out vec4 o;
void main() { o = subpassLoad(c) * 0.5 + vec4(0.125); }
