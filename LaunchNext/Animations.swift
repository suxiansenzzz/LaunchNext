import SwiftUI

enum LNAnimations {
    // MARK: - Springs - 优化性能的动画配置
    static var springFast: Animation {
        guard AnimationPreferences.isEnabled else { return .linear(duration: 0.0001) }
        return .spring(response: AnimationPreferences.springResponse, dampingFraction: 0.8)
    }

    /// The response of springFast. With its damping, the motion has settled by then.
    static var springFastResponse: TimeInterval { AnimationPreferences.springResponse }
    
    // MARK: - 性能优化的动画
    static var dragPreview: Animation {
        guard AnimationPreferences.isEnabled else { return .linear(duration: 0.0001) }
        return .easeOut(duration: AnimationPreferences.baseDuration)
    }
    static var gridUpdate: Animation {
        guard AnimationPreferences.isEnabled else { return .linear(duration: 0.0001) }
        return .easeInOut(duration: AnimationPreferences.baseDuration)
    }

    /// 分类浏览面板交叉淡入淡出。只包裹面板自身，避免全局 spring 逐帧重算整棵视图树。
    static var panelFade: Animation {
        guard AnimationPreferences.isEnabled else { return .linear(duration: 0.0001) }
        return .easeOut(duration: 0.16)
    }

    /// 文件夹打开时 header / 页码指示器的轻微淡出。CA 呈现负责主体动画。
    static var folderBackdrop: Animation {
        guard AnimationPreferences.isEnabled else { return .linear(duration: 0.0001) }
        return .easeOut(duration: 0.18)
    }

    /// 图标悬停与按压反馈：短促 easeOut 比弹簧更跟手，也没有过冲回弹。
    static var pressFeedback: Animation {
        guard AnimationPreferences.isEnabled else { return .linear(duration: 0.0001) }
        return .easeOut(duration: 0.12)
    }
    
    // MARK: - Transitions
    static var folderOpenTransition: AnyTransition {
        if AnimationPreferences.isEnabled {
            return AnyTransition.scale(scale: 0.95).combined(with: .opacity)
        } else {
            return AnyTransition.opacity
        }
    }
}

private enum AnimationPreferences {
    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: "enableAnimations") as? Bool ?? true
    }

    static var baseDuration: Double {
        let stored = UserDefaults.standard.double(forKey: "animationDuration")
        let value = stored == 0 ? 0.3 : stored
        return max(0.05, min(value, 1.5))
    }

    static var springResponse: Double {
        max(0.15, baseDuration)
    }
}
