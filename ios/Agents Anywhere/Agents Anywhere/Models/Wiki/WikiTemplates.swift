import Foundation

/// The four scaffolds offered when a vault is created.
///
/// The picker shows `structure` and `detail` only — templates have no names in
/// the UI. Content is written by the connector, deterministically, before the
/// app leaves the creation sheet.
nonisolated enum WikiTemplate: String, CaseIterable, Identifiable, Sendable {
    case notes
    case notesPersona
    case knowledgeBase
    case empty

    var id: String { rawValue }

    /// The one-line folder preview on the picker card.
    var structure: String {
        switch self {
        case .notes: return "收件箱 / 笔记 / 附件"
        case .notesPersona: return "收件箱 / 笔记 / 附件 / 关于我"
        case .knowledgeBase: return "raw / 三类笔记 / Index / Log"
        case .empty: return "空库 / 已有文件夹"
        }
    }

    var detail: String {
        switch self {
        case .notes: return "附使用说明和 3 个笔记模板"
        case .notesPersona: return "你的自我档案：性格、价值观、表达习惯，供 Agent 参考"
        case .knowledgeBase: return "资料整理成笔记，适合长期积累"
        case .empty: return "不生成任何文件；已有库直接挂载"
        }
    }

    /// 模板卡上露出的四个文件夹；persona 把「关于我」放到第一格。
    var highlightFolders: [String] {
        switch self {
        case .notes: return ["收件箱", "笔记", "附件", "模板"]
        case .notesPersona: return ["关于我", "收件箱", "笔记", "附件"]
        case .knowledgeBase: return ["raw", "随手记", "文献笔记", "永久笔记"]
        case .empty: return []
        }
    }

    var folders: [String] {
        switch self {
        case .notes:
            return ["收件箱", "笔记", "附件", "模板"]
        case .notesPersona:
            return ["收件箱", "笔记", "附件", "模板", "关于我", "关于我/素材"]
        case .knowledgeBase:
            return ["raw", "随手记", "文献笔记", "永久笔记", "附件"]
        case .empty:
            return []
        }
    }

    var files: [(path: String, content: String)] {
        switch self {
        case .notes:
            return [
                ("使用说明.md", Self.guide),
                ("AGENTS.md", Self.agentsRules),
                ("模板/会议记录.md", Self.meetingTemplate),
                ("模板/读书笔记.md", Self.readingTemplate),
                ("模板/想法.md", Self.ideaTemplate),
            ]
        case .notesPersona:
            return [
                ("使用说明.md", Self.guide),
                ("AGENTS.md", Self.agentsRules + "\n" + Self.interviewRules),
                ("模板/会议记录.md", Self.meetingTemplate),
                ("模板/读书笔记.md", Self.readingTemplate),
                ("模板/想法.md", Self.ideaTemplate),
                ("关于我/00-索引.md", Self.personaIndex),
                ("关于我/01-我是谁.md", Self.personaWho),
                ("关于我/02-时间线.md", Self.personaTimeline),
                ("关于我/03-性格与价值观.md", Self.personaValues),
                ("关于我/04-思维与决策.md", Self.personaThinking),
                ("关于我/05-表达风格.md", Self.personaStyle),
                ("关于我/06-品味与偏好.md", Self.personaTaste),
                ("关于我/07-关系.md", Self.personaRelations),
                ("关于我/08-问答.md", Self.personaQA),
                ("关于我/09-目标.md", Self.personaGoals),
            ]
        case .knowledgeBase:
            return [
                ("使用说明.md", Self.guide),
                ("AGENTS.md", Self.knowledgeAgentsRules),
                ("Index.md", Self.knowledgeIndex),
                ("Log.md", Self.knowledgeLog),
            ]
        case .empty:
            return []
        }
    }

    // MARK: - Shared copy

    private static let guide = """
    # 使用说明

    - 在 app 里新建、编辑、删除笔记。
    - 写 [[另一篇笔记]] 可以互相链接；笔记底部会显示反向链接。
    - 「收件箱」放随手记，「笔记」放整理后的内容，「附件」放图片和 PDF。
    - Agent 也能读写这个库：在对话里说「记到 Wiki」即可。
    - 「模板」里是会议记录、读书笔记、想法三种笔记骨架，可以直接复制。
    """

    private static let agentsRules = """
    # Wiki 使用约定

    这是一个由 Agents Anywhere 同步的 markdown 知识库。用户可能正在手机 app 里查看同一批文件。

    ## 规则

    - 写入前先读文件；不要覆盖没有读过的内容。
    - 不要删除或重命名文件；需要整理时先询问用户。
    - 笔记之间使用 [[双链]] 连接。
    - 新笔记先放进「收件箱」，整理后再移动到「笔记」。
    - 图片放进「附件」，用相对路径引用。
    - 不要在笔记里引用「素材」目录的路径。
    """

    private static let interviewRules = """
    ## 关于我：访谈规则

    仅在用户要求填写「关于我」时执行。

    - 以朋友聊天的方式提问：陈述句，不用问号，不用「吗」「呢」。
    - 每轮最多问 3 个问题，回答后接着聊，不逐条打勾。
    - 顺序：先问容易说的事实，再问偏好和观点。
    - 每个问题附一个例子，方便开口。
    - 用户说跳过，就留空，不再追问。
    - 回答比较笼统时，最多再问一次。
    - 每写完一篇，复述确认，并更新 00-索引.md。
    - 只记录用户说过的，不评价、不替用户总结。
    - 「表达风格」里的例句保留原样。
    - 健康、收入、家庭这些，用户不提就不问。

    ## 称呼

    - 优先读取 00-索引.md 的 `称呼` 字段；存在则直接使用，不再询问。
    - 仅从账号显示名得到的称呼视为暂定：先用，并说明可以更换。
    - 用户改口时立即使用新称呼，并更新索引。
    - 不从邮箱、手机号、用户名推断姓名。

    ## 访谈开场

    - 已有称呼：用「重新认识一下」开场，说明这次想多了解一些，不重复询问称呼。
    - 没有称呼：用「认识一下」开场，第一问询问称呼。
    """

    private static let meetingTemplate = """
    # 会议记录

    - 时间：
    - 参与人：
    - 主题：

    ## 结论

    ## 待办

    - [ ]
    """

    private static let readingTemplate = """
    # 读书笔记

    - 书名：
    - 作者：
    - 读完时间：

    ## 核心观点

    ## 我的想法

    ## 相关笔记
    """

    private static let ideaTemplate = """
    # 想法

    - 日期：
    - 触发：

    ## 内容

    ## 下一步
    """

    private static let personaIndex = """
    # 关于我

    称呼：
    蒸馏版本：未开始
    完成度：0/6

    ## 目录

    - [[01-我是谁]]
    - [[02-时间线]]
    - [[03-性格与价值观]]
    - [[04-思维与决策]]
    - [[05-表达风格]]
    - [[06-品味与偏好]]
    - [[07-关系]]
    - [[08-问答]]
    - [[09-目标]]

    > 访谈完成后，把「完成度」改成实际篇数；有改动的日子更新「蒸馏版本」。
    """

    private static let personaWho = """
    # 我是谁

    > 1. 你希望我怎么称呼你，现在主要在忙什么
    > 2. 如果只能用一句话介绍自己，你会怎么说
    > 3. 你最拿得出手的两样东西是什么，技能、作品、经历都算

    ## 称呼

    ## 一句话介绍

    ## 擅长与作品

    ## 当前重心
    """

    private static let personaTimeline = """
    # 时间线

    > 1. 过去几年里，哪件事对你影响最大
    > 2. 有没有哪个决定，现在回看是转折点
    > 3. 有没有一段经历，你常讲给别人听

    ## 重要经历

    ## 转折点

    ## 常讲的故事
    """

    private static let personaValues = """
    # 性格与价值观

    > 1. 朋友一般怎么评价你，好的坏的都可以说
    > 2. 什么情况下，你会决定不再和一个人来往
    > 3. 做选择时你最看重什么，钱、自由、被认可、安全感、成长，可以排个序
    > 4. 你觉得自己最大的缺点是什么，它带来过什么影响

    ## 朋友眼中的我

    ## 底线

    ## 选择排序

    ## 缺点与影响
    """

    private static let personaThinking = """
    # 思维与决策

    > 1. 遇到复杂问题，你通常先做什么
    > 2. 你更信数据还是直觉，举个例子说说
    > 3. 有没有常用的思考方法，或者一句常挂在嘴边的原则
    > 4. 什么情况下你会推翻自己原来的判断

    ## 第一步

    ## 数据与直觉

    ## 常用原则

    ## 推翻判断的条件
    """

    private static let personaStyle = """
    # 表达风格

    > 贴 10–20 句你最近说过的话就好，日常的就行。我会据此归纳用词和句式。

    ## 常用词

    ## 句式习惯

    ## 例句

    ## 不会用的词或语气
    """

    private static let personaTaste = """
    # 品味与偏好

    > 1. 最近喜欢什么，随便说几样
    > 2. 有哪些东西你明确不喜欢
    > 3. 做选择时，审美和实用怎么权衡

    ## 喜欢

    ## 不喜欢

    ## 取舍
    """

    private static let personaRelations = """
    # 关系

    > 只记录你愿意写的人；不想写就留空。

    ## 重要的人

    ## 相处方式
    """

    private static let personaQA = """
    # 问答

    > 1. 朋友找你借钱，你一般怎么处理
    > 2. 有人当众否定你的方案，你第一反应是什么
    > 3. 突然多出一天空闲，你会怎么安排
    > 4. 你怎么判断一个人靠不靠谱
    > 5. 最近一次让你觉得兴奋的事是什么

    ## 借钱

    ## 被否定

    ## 空闲的一天

    ## 判断一个人

    ## 最近兴奋的事
    """

    private static let personaGoals = """
    # 目标

    > 1. 长期想做成什么
    > 2. 今年最想完成的三件事
    > 3. 现在最大的阻碍是什么

    ## 长期

    ## 今年

    ## 阻碍
    """

    private static let knowledgeAgentsRules = """
    # 知识库使用约定

    这是一个由 Agents Anywhere 同步的 markdown 知识库。用户可能正在手机 app 里查看同一批文件。

    ## 目录

    - `raw/`：原始资料收件箱，agent 只读，不修改、不移动、不删除。
    - `随手记/`：快速记录，允许粗糙。
    - `文献笔记/`：消化多篇随手记或资料后的整理稿。
    - `永久笔记/`：可以长期引用的结论。
    - `附件/`：图片与 PDF。
    - `Index.md`：主题目录，由 agent 重建。

    ## 规则

    - 写入前先读文件；不要覆盖没有读过的内容。
    - 笔记之间使用 [[双链]]。
    - 不要在笔记里引用 `raw/` 的路径；需要图片时复制到 `附件/`。
    - 提升笔记等级（随手记 → 文献 → 永久）前先询问用户。
    - 每次写入在 `Log.md` 追加一行：`- 日期 | agent | 做了什么`。
    """

    private static let knowledgeIndex = """
    # 索引

    按主题列出所有笔记，每条一句话。由 agent 维护。

    ## 未分类
    """

    private static let knowledgeLog = """
    # 变更记录

    只追加，不修改。格式：`- 日期 | agent | 做了什么`
    """
}
