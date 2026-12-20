// SPDX-License-Identifier: GPL-2.0-only
// A pipeline whose fragment shader reads its colour attachment as an input attachment, in a subpass that reads and
// writes it, with or without rasterization-order access (argv[1]: "ordered" or "plain"), of format FMT (a VkFormat
// number; R8G8B8A8_UNORM). Only creates the pipeline: the driver compiles the shader, which AGX_MESA_DEBUG=shaders
// prints, where build.sh looks for the read of the tile (ld_tile) in both: a fragment shader compiled in a graphics
// pipeline library does not see the colour blend state's flag, so the patch reads the tile without it too.
// fullscreen.spv and ordered-read.spv are read from the current directory.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <vulkan/vulkan.h>

#define CK(x) do { VkResult r_ = (x); if (r_ != VK_SUCCESS) { fprintf(stderr, "%s: %d\n", #x, r_); exit(1); } } while (0)

static VkShaderModule module(VkDevice d, const char *path)
{
	FILE *f = fopen(path, "rb");
	if (!f) { perror(path); exit(1); }
	static char buf[65536];
	size_t n = fread(buf, 1, sizeof(buf), f);
	fclose(f);
	VkShaderModuleCreateInfo ci = {VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO, 0, 0, n, (const uint32_t *)buf};
	VkShaderModule m;
	CK(vkCreateShaderModule(d, &ci, 0, &m));
	return m;
}

int main(int argc, char **argv)
{
	int ordered = argc > 1 && !strcmp(argv[1], "ordered");
	VkApplicationInfo app = {VK_STRUCTURE_TYPE_APPLICATION_INFO, 0, "roaa", 1, 0, 0, VK_API_VERSION_1_3};
	VkInstanceCreateInfo ici = {VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, 0, 0, &app};
	VkInstance inst;
	CK(vkCreateInstance(&ici, 0, &inst));
	uint32_t n = 1;
	VkPhysicalDevice pd;
	CK(vkEnumeratePhysicalDevices(inst, &n, &pd));

	VkPhysicalDeviceRasterizationOrderAttachmentAccessFeaturesEXT roaa = {
	    VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_RASTERIZATION_ORDER_ATTACHMENT_ACCESS_FEATURES_EXT};
	VkPhysicalDeviceFeatures2 f2 = {VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2, &roaa};
	vkGetPhysicalDeviceFeatures2(pd, &f2);
	printf("rasterizationOrderColorAttachmentAccess %u\n", roaa.rasterizationOrderColorAttachmentAccess);

	float prio = 1;
	VkDeviceQueueCreateInfo q = {VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, 0, 0, 0, 1, &prio};
	const char *ext = VK_EXT_RASTERIZATION_ORDER_ATTACHMENT_ACCESS_EXTENSION_NAME;
	VkPhysicalDeviceRasterizationOrderAttachmentAccessFeaturesEXT on = {
	    VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_RASTERIZATION_ORDER_ATTACHMENT_ACCESS_FEATURES_EXT, 0, VK_TRUE};
	VkDeviceCreateInfo dci = {VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, &on, 0, 1, &q, 0, 0, 1, &ext};
	VkDevice d;
	CK(vkCreateDevice(pd, &dci, 0, &d));

	VkAttachmentDescription att = {0, getenv("FMT") ? (VkFormat)atoi(getenv("FMT")) : VK_FORMAT_R8G8B8A8_UNORM, VK_SAMPLE_COUNT_1_BIT, VK_ATTACHMENT_LOAD_OP_LOAD,
	    VK_ATTACHMENT_STORE_OP_STORE, VK_ATTACHMENT_LOAD_OP_DONT_CARE, VK_ATTACHMENT_STORE_OP_DONT_CARE,
	    VK_IMAGE_LAYOUT_GENERAL, VK_IMAGE_LAYOUT_GENERAL};
	VkAttachmentReference ref = {0, VK_IMAGE_LAYOUT_GENERAL};
	VkSubpassDescription sp = {ordered ? VK_SUBPASS_DESCRIPTION_RASTERIZATION_ORDER_ATTACHMENT_COLOR_ACCESS_BIT_EXT : 0,
	    VK_PIPELINE_BIND_POINT_GRAPHICS, 1, &ref, 1, &ref};
	VkSubpassDependency self = {0, 0, VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT,
	    VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT, VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT, VK_ACCESS_INPUT_ATTACHMENT_READ_BIT,
	    VK_DEPENDENCY_BY_REGION_BIT};
	VkRenderPassCreateInfo rpci = {VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO, 0, 0, 1, &att, 1, &sp, 1, &self};
	VkRenderPass rp;
	CK(vkCreateRenderPass(d, &rpci, 0, &rp));

	VkDescriptorSetLayoutBinding b = {0, VK_DESCRIPTOR_TYPE_INPUT_ATTACHMENT, 1, VK_SHADER_STAGE_FRAGMENT_BIT};
	VkDescriptorSetLayoutCreateInfo dslci = {VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO, 0, 0, 1, &b};
	VkDescriptorSetLayout dsl;
	CK(vkCreateDescriptorSetLayout(d, &dslci, 0, &dsl));
	VkPipelineLayoutCreateInfo plci = {VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO, 0, 0, 1, &dsl};
	VkPipelineLayout pl;
	CK(vkCreatePipelineLayout(d, &plci, 0, &pl));

	VkPipelineShaderStageCreateInfo st[2] = {
	    {VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, 0, 0, VK_SHADER_STAGE_VERTEX_BIT, module(d, "fullscreen.spv"), "main"},
	    {VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, 0, 0, VK_SHADER_STAGE_FRAGMENT_BIT, module(d, "ordered-read.spv"), "main"}};
	VkPipelineVertexInputStateCreateInfo vi = {VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO};
	VkPipelineInputAssemblyStateCreateInfo ia = {VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO, 0, 0,
	    VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST};
	VkViewport vp = {0, 0, 64, 64, 0, 1};
	VkRect2D sc = {{0, 0}, {64, 64}};
	VkPipelineViewportStateCreateInfo vps = {VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO, 0, 0, 1, &vp, 1, &sc};
	VkPipelineRasterizationStateCreateInfo rs = {VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO};
	rs.lineWidth = 1;
	VkPipelineMultisampleStateCreateInfo ms = {VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO, 0, 0,
	    VK_SAMPLE_COUNT_1_BIT};
	VkPipelineColorBlendAttachmentState cba = {0};
	cba.colorWriteMask = 0xf;
	VkPipelineColorBlendStateCreateInfo cb = {VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO,
	    0, ordered ? VK_PIPELINE_COLOR_BLEND_STATE_CREATE_RASTERIZATION_ORDER_ATTACHMENT_ACCESS_BIT_EXT : 0, 0, 0, 1, &cba};
	VkGraphicsPipelineCreateInfo gci = {VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO, 0, 0, 2, st, &vi, &ia, 0,
	    &vps, &rs, &ms, 0, &cb, 0, pl, rp, 0};
	VkPipeline p;
	CK(vkCreateGraphicsPipelines(d, 0, 1, &gci, 0, &p));
	printf("pipeline created (%s)\n", ordered ? "ordered" : "plain");
	return 0;
}
