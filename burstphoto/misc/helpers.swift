import Foundation
import MetalPerformanceShaders

func create_pipeline(with_function_name function_name: String, and_label label: String) -> MTLComputePipelineState {
    let _descriptor = MTLComputePipelineDescriptor()
    _descriptor.computeFunction = mfl.makeFunction(name: function_name)
    _descriptor.label = label
    return try! device.makeComputePipelineState(descriptor: _descriptor, options: []).0
}
