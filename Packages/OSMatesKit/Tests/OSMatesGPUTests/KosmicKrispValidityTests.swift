import CVulkan
import Testing

extension KosmicKrispFeatureTests {
    // FB25499479: Metal computes the shift in 64 bits when its result only indexes an address.
    @Test(.enabled(if: KosmicKrispFeatureTests.hasMetal4)) func shiftsAnAddressOffsetIn32Bits() throws {
        var features = VkPhysicalDeviceFeatures()
        features.shaderInt64 = VK_TRUE
        let device = try VulkanDevice(VulkanInstance.bundledKosmicKrisp(), features: features, bufferAddresses: true)
        let (data, words) = try device.hostBuffer(size: 128, addressed: true)
        for index in 0..<32 { words.storeBytes(of: UInt32(100 + index), toByteOffset: index * 4, as: UInt32.self) }
        let (buffer, contents) = try device.hostBuffer(size: 72)
        for index in 0..<8 {
            contents.storeBytes(of: UInt32(index + 1) << 28 | UInt32(index), toByteOffset: index * 4, as: UInt32.self)
        }
        contents.storeBytes(of: try device.address(of: data), toByteOffset: 64, as: UInt64.self)

        let (set, setLayout) = try device.storageBufferSet(buffer)
        let layout = try device.pipelineLayout(setLayout: setLayout)
        let pipeline = try device.computePipeline(SPIRVModule.loadsAtAShiftedOffset(), layout: layout)
        try device.submit { commands in
            try commands.bind(pipeline, at: VK_PIPELINE_BIND_POINT_COMPUTE)
            try commands.bind(set, layout: layout, at: VK_PIPELINE_BIND_POINT_COMPUTE)
            try commands.dispatch(groups: 1)
            try commands.computeWritesVisibleToTheHost()
        }

        let loaded = (8..<16).map { contents.load(fromByteOffset: $0 * 4, as: UInt32.self) }
        #expect(loaded == (0..<8).map { UInt32(100 + $0 * 4) })
    }

    @Test(.enabled(if: KosmicKrispFeatureTests.hasMetal4)) func refusesTheCounterOfABinarySemaphore() throws {
        let device = try VulkanDevice(VulkanInstance.bundledKosmicKrisp())
        var info = VkSemaphoreCreateInfo()
        info.sType = VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO
        let semaphore = try device.create("vkCreateSemaphore", info, destroyWith: "vkDestroySemaphore")

        var value: UInt64 = 1
        let result = try device.vulkan.function(
            "vkGetSemaphoreCounterValue", as: PFN_vkGetSemaphoreCounterValue.self)(device.handle, semaphore, &value)
        #expect(result != VK_SUCCESS)
        #expect(value == 0)
    }

    @Test(.enabled(if: KosmicKrispFeatureTests.hasMetal4)) func takesADepthResolveWithoutADepthAttachment() throws {
        let device = try VulkanDevice(VulkanInstance.bundledKosmicKrisp())
        let arena = VulkanArena()
        var attachment = VkAttachmentDescription2()
        attachment.sType = VK_STRUCTURE_TYPE_ATTACHMENT_DESCRIPTION_2
        attachment.format = VK_FORMAT_D32_SFLOAT
        attachment.samples = VK_SAMPLE_COUNT_1_BIT
        attachment.finalLayout = VK_IMAGE_LAYOUT_GENERAL
        var reference = VkAttachmentReference2()
        reference.sType = VK_STRUCTURE_TYPE_ATTACHMENT_REFERENCE_2
        reference.layout = VK_IMAGE_LAYOUT_GENERAL
        var resolve = VkSubpassDescriptionDepthStencilResolve()
        resolve.sType = VK_STRUCTURE_TYPE_SUBPASS_DESCRIPTION_DEPTH_STENCIL_RESOLVE
        resolve.depthResolveMode = VK_RESOLVE_MODE_SAMPLE_ZERO_BIT
        resolve.pDepthStencilResolveAttachment = arena.value(reference)
        var subpass = VkSubpassDescription2()
        subpass.sType = VK_STRUCTURE_TYPE_SUBPASS_DESCRIPTION_2
        subpass.pNext = UnsafeRawPointer(arena.value(resolve))
        var info = VkRenderPassCreateInfo2()
        info.sType = VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO_2
        info.attachmentCount = 1
        info.pAttachments = arena.value(attachment)
        info.subpassCount = 1
        info.pSubpasses = arena.value(subpass)

        #expect(throws: Never.self) {
            try device.create("vkCreateRenderPass2", info, destroyWith: "vkDestroyRenderPass")
        }
    }

    @Test(.enabled(if: KosmicKrispFeatureTests.hasMetal4)) func nestsSecondariesUpToItsLimit() throws {
        let device = try VulkanDevice(VulkanInstance.bundledKosmicKrisp())
        var nested = try device.record(VK_COMMAND_BUFFER_LEVEL_SECONDARY) { _ in }
        for _ in 0..<16 {
            let inner = nested
            nested = try device.record(VK_COMMAND_BUFFER_LEVEL_SECONDARY) { try $0.execute(inner) }
        }
        let tooDeep = try device.record(VK_COMMAND_BUFFER_LEVEL_SECONDARY) { [nested] in try $0.execute(nested) }
        let itself = try device.record(VK_COMMAND_BUFFER_LEVEL_SECONDARY) { try $0.execute($0.buffer) }

        #expect(throws: Never.self) { try device.submit { [nested] in try $0.execute(nested) } }
        #expect(throws: VulkanFailure.self) { try device.submit { try $0.execute(tooDeep) } }
        #expect(throws: VulkanFailure.self) { try device.submit { try $0.execute(itself) } }
    }

    @Test(.enabled(if: KosmicKrispFeatureTests.hasMetal4)) func recordsPushConstantsWithoutALayout() throws {
        let device = try VulkanDevice(
            VulkanInstance.bundledKosmicKrisp(), extensions: [VK_KHR_MAINTENANCE_6_EXTENSION_NAME])
        let (_, setLayout) = try device.storageBufferSet(device.hostBuffer(size: 16).buffer)
        let arena = VulkanArena()
        var range = VkPushConstantRange()
        range.stageFlags = VK_SHADER_STAGE_COMPUTE_BIT.rawValue
        range.size = 4
        var chained = VkPipelineLayoutCreateInfo()
        chained.sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO
        chained.flags = VK_PIPELINE_LAYOUT_CREATE_INDEPENDENT_SETS_BIT_EXT.rawValue
        chained.setLayoutCount = 2
        chained.pSetLayouts = arena.values([setLayout, nil])
        chained.pushConstantRangeCount = 1
        chained.pPushConstantRanges = arena.value(range)
        var push = VkPushConstantsInfo()
        push.sType = VK_STRUCTURE_TYPE_PUSH_CONSTANTS_INFO
        push.pNext = UnsafeRawPointer(arena.value(chained))
        push.layout = try device.pipelineLayout(setLayout: setLayout, pushConstants: range)
        push.stageFlags = range.stageFlags
        push.size = 4
        push.pValues = UnsafeRawPointer(arena.value(UInt32(1)))

        let secondary = try device.record(VK_COMMAND_BUFFER_LEVEL_SECONDARY) { commands in
            let pushConstants = try device.vulkan.function(
                "vkCmdPushConstants2KHR", as: PFN_vkCmdPushConstants2KHR.self)
            pushConstants(commands.buffer, &push)
            push.layout = nil
            pushConstants(commands.buffer, &push)
        }
        #expect(throws: Never.self) { try device.submit { try $0.execute(secondary) } }
    }

    @Test(.enabled(if: KosmicKrispFeatureTests.hasPlacementSparse)) func dropsASparseBindOfAnOrdinaryImage() throws {
        var features = VkPhysicalDeviceFeatures()
        features.sparseBinding = VK_TRUE
        let device = try VulkanDevice(VulkanInstance.bundledKosmicKrisp(), features: features)
        let target = try device.linearImage(
            format: VK_FORMAT_R8G8B8A8_UNORM, width: 256, height: 256, usage: VK_IMAGE_USAGE_SAMPLED_BIT)

        #expect(throws: Never.self) { try device.bindsOneTile(of: target.image) }
    }
}
