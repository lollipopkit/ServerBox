//! Strongly-typed fluent builders for all [`UiNode`] variants.
//!
//! Because every public schema enum and struct in `sbm_plugin_sdk` is marked
//! `#[non_exhaustive]` to guarantee source-compatible evolution when optional
//! fields or new primitives are added, plugins construct nodes via these
//! constructors and builders instead of struct literals.

use serde_json::Value;

use crate::{
    UiActionSpec, UiChartSeries, UiDataColumn, UiHeatCell, UiImageFit, UiItemMenuAction, UiNode,
    UiOption, UiSortOption, UiTone,
};

macro_rules! impl_into_ui_node {
    ($($ty:ty),* $(,)?) => {
        $(
            impl From<$ty> for UiNode {
                fn from(b: $ty) -> Self {
                    b.build()
                }
            }
        )*
    };
}

impl UiNode {
    pub fn column(spacing: f32, children: Vec<UiNode>) -> Self {
        Self::Column { spacing: Some(spacing), children }
    }

    pub fn column_builder(children: Vec<UiNode>) -> UiColumnBuilder {
        UiColumnBuilder { spacing: None, children }
    }

    pub fn row(spacing: f32, children: Vec<UiNode>) -> Self {
        Self::Row { spacing: Some(spacing), justify: None, children }
    }

    pub fn row_between(spacing: f32, children: Vec<UiNode>) -> Self {
        Self::Row { spacing: Some(spacing), justify: Some("between".into()), children }
    }

    pub fn row_builder(children: Vec<UiNode>) -> UiRowBuilder {
        UiRowBuilder { spacing: None, justify: None, children }
    }

    pub fn grid(columns: u8, spacing: f32, children: Vec<UiNode>) -> Self {
        Self::Grid { columns, spacing: Some(spacing), children }
    }

    pub fn grid_builder(columns: u8, children: Vec<UiNode>) -> UiGridBuilder {
        UiGridBuilder { columns, spacing: None, children }
    }

    pub fn card(title: Option<impl Into<String>>, children: Vec<UiNode>) -> Self {
        Self::Card { title: title.map(Into::into), subtitle: None, children }
    }

    pub fn card_builder(children: Vec<UiNode>) -> UiCardBuilder {
        UiCardBuilder { title: None, subtitle: None, children }
    }

    pub fn settings_group(title: Option<impl Into<String>>, children: Vec<UiNode>) -> Self {
        Self::SettingsGroup { title: title.map(Into::into), children }
    }

    pub fn list_tile(title: impl Into<String>) -> UiListTileBuilder {
        UiListTileBuilder {
            title: title.into(),
            subtitle: None,
            leading_icon: None,
            leading_image: None,
            trailing_text: None,
            action_id: None,
            action: None,
        }
    }

    pub fn kv(label: impl Into<String>, value: impl Into<String>) -> Self {
        Self::KvRow {
            label: label.into(),
            value: value.into(),
            value_key: None,
            monospace: false,
        }
    }

    pub fn kv_mono(label: impl Into<String>, value: impl Into<String>) -> Self {
        Self::KvRow {
            label: label.into(),
            value: value.into(),
            value_key: None,
            monospace: true,
        }
    }

    pub fn kv_bound(label: impl Into<String>, value_key: impl Into<String>, monospace: bool) -> Self {
        Self::KvRow {
            label: label.into(),
            value: String::new(),
            value_key: Some(value_key.into()),
            monospace,
        }
    }

    pub fn kv_builder(label: impl Into<String>) -> UiKvRowBuilder {
        UiKvRowBuilder {
            label: label.into(),
            value: String::new(),
            value_key: None,
            monospace: false,
        }
    }

    pub fn stat(label: impl Into<String>) -> UiStatBuilder {
        UiStatBuilder {
            label: label.into(),
            value: String::new(),
            value_key: None,
            delta: None,
            delta_key: None,
            tone: None,
        }
    }

    pub fn stat_bound(
        label: impl Into<String>,
        value_key: impl Into<String>,
        tone: Option<UiTone>,
    ) -> Self {
        Self::Stat {
            label: label.into(),
            value: String::new(),
            value_key: Some(value_key.into()),
            delta: None,
            delta_key: None,
            tone,
        }
    }

    pub fn badge(text: impl Into<String>) -> UiBadgeBuilder {
        UiBadgeBuilder { text: text.into(), text_key: None, icon: None, tone: None }
    }

    pub fn badge_bound(text_key: impl Into<String>) -> UiBadgeBuilder {
        UiBadgeBuilder {
            text: String::new(),
            text_key: Some(text_key.into()),
            icon: None,
            tone: None,
        }
    }

    pub fn text(text: impl Into<String>) -> UiTextBuilder {
        UiTextBuilder {
            text: text.into(),
            text_key: None,
            style: None,
            monospace: false,
            tone: None,
        }
    }

    pub fn text_bound(text_key: impl Into<String>) -> UiTextBuilder {
        UiTextBuilder {
            text: String::new(),
            text_key: Some(text_key.into()),
            style: None,
            monospace: false,
            tone: None,
        }
    }

    pub fn markdown(data: impl Into<String>) -> Self {
        Self::Markdown { data: data.into() }
    }

    pub fn log_view(lines: Vec<String>) -> Self {
        Self::LogView { lines, lines_key: None }
    }

    pub fn log_view_bound(lines_key: impl Into<String>) -> Self {
        Self::LogView { lines: Vec::new(), lines_key: Some(lines_key.into()) }
    }

    pub fn log_view_builder() -> UiLogViewBuilder {
        UiLogViewBuilder { lines: Vec::new(), lines_key: None }
    }

    pub fn progress() -> UiProgressBuilder {
        UiProgressBuilder { value: None, value_key: None, label: None }
    }

    pub fn button(id: impl Into<String>, label: impl Into<String>) -> UiButtonBuilder {
        UiButtonBuilder {
            id: id.into(),
            label: label.into(),
            icon: None,
            primary: false,
            destructive: false,
            disabled: false,
            disabled_key: None,
            action: None,
        }
    }

    pub fn button_action(
        id: impl Into<String>,
        label: impl Into<String>,
        action: UiActionSpec,
    ) -> Self {
        Self::Button {
            id: id.into(),
            label: label.into(),
            icon: None,
            primary: false,
            destructive: false,
            disabled: false,
            disabled_key: None,
            action: Some(action),
        }
    }

    pub fn input(id: impl Into<String>) -> UiInputBuilder {
        UiInputBuilder {
            id: id.into(),
            label: None,
            placeholder: None,
            value: String::new(),
            bind: None,
            obscure: false,
        }
    }

    pub fn switch(id: impl Into<String>, label: impl Into<String>) -> UiSwitchBuilder {
        UiSwitchBuilder {
            id: id.into(),
            label: label.into(),
            subtitle: None,
            value: false,
            bind: None,
            action: None,
        }
    }

    pub fn table(columns: Vec<String>, rows: Vec<Vec<String>>) -> Self {
        Self::Table { columns, rows }
    }

    pub fn tabs(id: impl Into<String>, options: Vec<UiOption>) -> UiTabsBuilder {
        UiTabsBuilder {
            id: id.into(),
            selected: String::new(),
            bind: None,
            options,
            action: None,
        }
    }

    pub fn select(id: impl Into<String>, options: Vec<UiOption>) -> UiSelectBuilder {
        UiSelectBuilder {
            id: id.into(),
            label: None,
            value: String::new(),
            bind: None,
            options,
            action: None,
        }
    }

    pub fn chip_group(id: impl Into<String>, options: Vec<UiOption>) -> UiChipGroupBuilder {
        UiChipGroupBuilder {
            id: id.into(),
            selected: Vec::new(),
            bind: None,
            multi: false,
            options,
            action: None,
        }
    }

    pub fn search_bar(
        id: impl Into<String>,
        bind: impl Into<String>,
        placeholder: impl Into<String>,
    ) -> Self {
        Self::SearchBar {
            id: id.into(),
            bind: bind.into(),
            placeholder: Some(placeholder.into()),
        }
    }

    pub fn search_bar_builder(id: impl Into<String>, bind: impl Into<String>) -> UiSearchBarBuilder {
        UiSearchBarBuilder { id: id.into(), bind: bind.into(), placeholder: None }
    }

    pub fn sort(id: impl Into<String>, options: Vec<UiSortOption>) -> UiSortBuilder {
        UiSortBuilder {
            id: id.into(),
            bind: None,
            desc_bind: None,
            value: None,
            descending: false,
            options,
            action: None,
        }
    }

    pub fn data_table(
        id: impl Into<String>,
        items_key: impl Into<String>,
        item_key: impl Into<String>,
        columns: Vec<UiDataColumn>,
    ) -> UiDataTableBuilder {
        UiDataTableBuilder {
            id: id.into(),
            items_key: items_key.into(),
            item_key: item_key.into(),
            columns,
            sort_key_bind: None,
            sort_desc_bind: None,
            row_action: None,
            empty_text: None,
            dense: false,
        }
    }

    pub fn cond(key: impl Into<String>) -> UiCondBuilder {
        UiCondBuilder {
            key: key.into(),
            equals: None,
            truthy: None,
            then: Vec::new(),
            otherwise: Vec::new(),
        }
    }

    pub fn section_header(label: impl Into<String>) -> Self {
        Self::SectionHeader { label: label.into(), count_key: None }
    }

    pub fn section_header_bound(label: impl Into<String>, count_key: impl Into<String>) -> Self {
        Self::SectionHeader { label: label.into(), count_key: Some(count_key.into()) }
    }

    pub fn banner(label: impl Into<String>) -> UiBannerBuilder {
        UiBannerBuilder {
            icon: None,
            label: label.into(),
            title: String::new(),
            title_key: None,
            trailing: None,
            trailing_key: None,
            monospace: false,
            tone: None,
            action: None,
        }
    }

    pub fn expand(title: impl Into<String>, children: Vec<UiNode>) -> UiExpandBuilder {
        UiExpandBuilder {
            title: title.into(),
            subtitle: None,
            subtitle_key: None,
            icon: None,
            children,
        }
    }

    pub fn item_list(
        id: impl Into<String>,
        items_key: impl Into<String>,
        item_key: impl Into<String>,
        title_field: impl Into<String>,
    ) -> UiItemListBuilder {
        UiItemListBuilder {
            id: id.into(),
            items_key: items_key.into(),
            item_key: item_key.into(),
            title_field: title_field.into(),
            subtitle_field: None,
            subtitle_prefix: None,
            subtitle_monospace: false,
            badge_field: None,
            tag_field: None,
            meta_field: None,
            enabled_field: None,
            toggle_action: None,
            row_action: None,
            menu_actions: Vec::new(),
            empty_text: None,
            empty_icon: None,
        }
    }

    pub fn sparkline(metric_key: impl Into<String>) -> Self {
        Self::Sparkline {
            metric_key: Some(metric_key.into()),
            labels: Vec::new(),
            window_secs: Some(300),
            values: Vec::new(),
            values_key: None,
            tone: None,
            height: None,
            label: None,
        }
    }

    pub fn sparkline_builder() -> UiSparklineBuilder {
        UiSparklineBuilder {
            metric_key: None,
            labels: Vec::new(),
            window_secs: None,
            values: Vec::new(),
            values_key: None,
            tone: None,
            height: None,
            label: None,
        }
    }

    pub fn time_series_chart(
        title: Option<impl Into<String>>,
        series: Vec<UiChartSeries>,
        unit: Option<impl Into<String>>,
    ) -> Self {
        Self::TimeSeriesChart {
            title: title.map(Into::into),
            series,
            window_secs: Some(300),
            unit: unit.map(Into::into),
            y_max: None,
            height: None,
            area_fill: true,
        }
    }

    pub fn time_series_chart_builder(series: Vec<UiChartSeries>) -> UiTimeSeriesChartBuilder {
        UiTimeSeriesChartBuilder {
            title: None,
            series,
            window_secs: None,
            unit: None,
            y_max: None,
            height: None,
            area_fill: true,
        }
    }

    pub fn heat_grid(title: Option<impl Into<String>>, cells: Vec<UiHeatCell>) -> Self {
        Self::HeatGrid {
            title: title.map(Into::into),
            cells,
            cells_key: None,
            metric_prefix: None,
            max_value: None,
            columns: None,
        }
    }

    pub fn heat_grid_builder() -> UiHeatGridBuilder {
        UiHeatGridBuilder {
            title: None,
            cells: Vec::new(),
            cells_key: None,
            metric_prefix: None,
            max_value: None,
            columns: None,
        }
    }

    pub fn image(src: impl Into<String>) -> Self {
        Self::Image {
            src: Some(src.into()),
            src_key: None,
            alt: None,
            width: None,
            height: None,
            fit: None,
            radius: None,
        }
    }

    pub fn image_bound(src_key: impl Into<String>) -> Self {
        Self::Image {
            src: None,
            src_key: Some(src_key.into()),
            alt: None,
            width: None,
            height: None,
            fit: None,
            radius: None,
        }
    }

    pub fn image_builder() -> UiImageBuilder {
        UiImageBuilder {
            src: None,
            src_key: None,
            alt: None,
            width: None,
            height: None,
            fit: None,
            radius: None,
        }
    }

    pub fn divider() -> Self {
        Self::Divider
    }

    pub fn hidden() -> Self {
        Self::Hidden
    }

    pub fn empty(title: impl Into<String>, icon: Option<impl Into<String>>) -> Self {
        Self::Empty {
            title: title.into(),
            subtitle: None,
            subtitle_key: None,
            icon: icon.map(Into::into),
            action_label: None,
            action: None,
        }
    }

    pub fn empty_builder(title: impl Into<String>) -> UiEmptyBuilder {
        UiEmptyBuilder {
            title: title.into(),
            subtitle: None,
            subtitle_key: None,
            icon: None,
            action_label: None,
            action: None,
        }
    }
}

#[derive(Debug, Clone)]
pub struct UiColumnBuilder {
    spacing: Option<f32>,
    children: Vec<UiNode>,
}

impl UiColumnBuilder {
    pub fn spacing(mut self, spacing: f32) -> Self {
        self.spacing = Some(spacing);
        self
    }

    pub fn build(self) -> UiNode {
        UiNode::Column { spacing: self.spacing, children: self.children }
    }
}

#[derive(Debug, Clone)]
pub struct UiRowBuilder {
    spacing: Option<f32>,
    justify: Option<String>,
    children: Vec<UiNode>,
}

impl UiRowBuilder {
    pub fn spacing(mut self, spacing: f32) -> Self {
        self.spacing = Some(spacing);
        self
    }

    pub fn justify(mut self, justify: impl Into<String>) -> Self {
        self.justify = Some(justify.into());
        self
    }

    pub fn build(self) -> UiNode {
        UiNode::Row { spacing: self.spacing, justify: self.justify, children: self.children }
    }
}

#[derive(Debug, Clone)]
pub struct UiGridBuilder {
    columns: u8,
    spacing: Option<f32>,
    children: Vec<UiNode>,
}

impl UiGridBuilder {
    pub fn spacing(mut self, spacing: f32) -> Self {
        self.spacing = Some(spacing);
        self
    }

    pub fn build(self) -> UiNode {
        UiNode::Grid { columns: self.columns, spacing: self.spacing, children: self.children }
    }
}

#[derive(Debug, Clone)]
pub struct UiCardBuilder {
    title: Option<String>,
    subtitle: Option<String>,
    children: Vec<UiNode>,
}

impl UiCardBuilder {
    pub fn title(mut self, title: impl Into<String>) -> Self {
        self.title = Some(title.into());
        self
    }

    pub fn subtitle(mut self, subtitle: impl Into<String>) -> Self {
        self.subtitle = Some(subtitle.into());
        self
    }

    pub fn build(self) -> UiNode {
        UiNode::Card { title: self.title, subtitle: self.subtitle, children: self.children }
    }
}

#[derive(Debug, Clone)]
pub struct UiListTileBuilder {
    title: String,
    subtitle: Option<String>,
    leading_icon: Option<String>,
    leading_image: Option<String>,
    trailing_text: Option<String>,
    action_id: Option<String>,
    action: Option<UiActionSpec>,
}

impl UiListTileBuilder {
    pub fn subtitle(mut self, subtitle: impl Into<String>) -> Self {
        self.subtitle = Some(subtitle.into());
        self
    }

    pub fn subtitle_opt(mut self, subtitle: Option<impl Into<String>>) -> Self {
        self.subtitle = subtitle.map(Into::into);
        self
    }

    pub fn leading_icon(mut self, icon: impl Into<String>) -> Self {
        self.leading_icon = Some(icon.into());
        self
    }

    pub fn leading_image(mut self, image: impl Into<String>) -> Self {
        self.leading_image = Some(image.into());
        self
    }

    pub fn trailing_text(mut self, text: impl Into<String>) -> Self {
        self.trailing_text = Some(text.into());
        self
    }

    pub fn trailing_text_opt(mut self, text: Option<impl Into<String>>) -> Self {
        self.trailing_text = text.map(Into::into);
        self
    }

    pub fn action_id(mut self, action_id: impl Into<String>) -> Self {
        self.action_id = Some(action_id.into());
        self
    }

    pub fn action(mut self, action: UiActionSpec) -> Self {
        self.action = Some(action);
        self
    }

    pub fn build(self) -> UiNode {
        UiNode::ListTile {
            title: self.title,
            subtitle: self.subtitle,
            leading_icon: self.leading_icon,
            leading_image: self.leading_image,
            trailing_text: self.trailing_text,
            action_id: self.action_id,
            action: self.action,
        }
    }
}

#[derive(Debug, Clone)]
pub struct UiStatBuilder {
    label: String,
    value: String,
    value_key: Option<String>,
    delta: Option<String>,
    delta_key: Option<String>,
    tone: Option<UiTone>,
}

impl UiStatBuilder {
    pub fn value(mut self, value: impl Into<String>) -> Self {
        self.value = value.into();
        self
    }

    pub fn value_key(mut self, key: impl Into<String>) -> Self {
        self.value_key = Some(key.into());
        self
    }

    pub fn delta(mut self, delta: impl Into<String>) -> Self {
        self.delta = Some(delta.into());
        self
    }

    pub fn delta_key(mut self, key: impl Into<String>) -> Self {
        self.delta_key = Some(key.into());
        self
    }

    pub fn tone(mut self, tone: UiTone) -> Self {
        self.tone = Some(tone);
        self
    }

    pub fn tone_opt(mut self, tone: Option<UiTone>) -> Self {
        self.tone = tone;
        self
    }

    pub fn build(self) -> UiNode {
        UiNode::Stat {
            label: self.label,
            value: self.value,
            value_key: self.value_key,
            delta: self.delta,
            delta_key: self.delta_key,
            tone: self.tone,
        }
    }
}

#[derive(Debug, Clone)]
pub struct UiBadgeBuilder {
    text: String,
    text_key: Option<String>,
    icon: Option<String>,
    tone: Option<UiTone>,
}

impl UiBadgeBuilder {
    pub fn text(mut self, text: impl Into<String>) -> Self {
        self.text = text.into();
        self
    }

    pub fn text_key(mut self, key: impl Into<String>) -> Self {
        self.text_key = Some(key.into());
        self
    }

    pub fn icon(mut self, icon: impl Into<String>) -> Self {
        self.icon = Some(icon.into());
        self
    }

    pub fn tone(mut self, tone: UiTone) -> Self {
        self.tone = Some(tone);
        self
    }

    pub fn tone_opt(mut self, tone: Option<UiTone>) -> Self {
        self.tone = tone;
        self
    }

    pub fn build(self) -> UiNode {
        UiNode::Badge {
            text: self.text,
            text_key: self.text_key,
            icon: self.icon,
            tone: self.tone,
        }
    }
}

#[derive(Debug, Clone)]
pub struct UiTextBuilder {
    text: String,
    text_key: Option<String>,
    style: Option<String>,
    monospace: bool,
    tone: Option<UiTone>,
}

impl UiTextBuilder {
    pub fn text(mut self, text: impl Into<String>) -> Self {
        self.text = text.into();
        self
    }

    pub fn text_key(mut self, key: impl Into<String>) -> Self {
        self.text_key = Some(key.into());
        self
    }

    pub fn style(mut self, style: impl Into<String>) -> Self {
        self.style = Some(style.into());
        self
    }

    pub fn monospace(mut self, monospace: bool) -> Self {
        self.monospace = monospace;
        self
    }

    pub fn tone(mut self, tone: UiTone) -> Self {
        self.tone = Some(tone);
        self
    }

    pub fn tone_opt(mut self, tone: Option<UiTone>) -> Self {
        self.tone = tone;
        self
    }

    pub fn build(self) -> UiNode {
        UiNode::Text {
            text: self.text,
            text_key: self.text_key,
            style: self.style,
            monospace: self.monospace,
            tone: self.tone,
        }
    }
}

#[derive(Debug, Clone)]
pub struct UiProgressBuilder {
    value: Option<f32>,
    value_key: Option<String>,
    label: Option<String>,
}

impl UiProgressBuilder {
    pub fn value(mut self, value: f32) -> Self {
        self.value = Some(value);
        self
    }

    pub fn value_opt(mut self, value: Option<f32>) -> Self {
        self.value = value;
        self
    }

    pub fn value_key(mut self, key: impl Into<String>) -> Self {
        self.value_key = Some(key.into());
        self
    }

    pub fn label(mut self, label: impl Into<String>) -> Self {
        self.label = Some(label.into());
        self
    }

    pub fn label_opt(mut self, label: Option<impl Into<String>>) -> Self {
        self.label = label.map(Into::into);
        self
    }

    pub fn build(self) -> UiNode {
        UiNode::Progress { value: self.value, value_key: self.value_key, label: self.label }
    }
}

#[derive(Debug, Clone)]
pub struct UiButtonBuilder {
    id: String,
    label: String,
    icon: Option<String>,
    primary: bool,
    destructive: bool,
    disabled: bool,
    disabled_key: Option<String>,
    action: Option<UiActionSpec>,
}

impl UiButtonBuilder {
    pub fn icon(mut self, icon: impl Into<String>) -> Self {
        self.icon = Some(icon.into());
        self
    }

    pub fn primary(mut self, primary: bool) -> Self {
        self.primary = primary;
        self
    }

    pub fn destructive(mut self, destructive: bool) -> Self {
        self.destructive = destructive;
        self
    }

    pub fn disabled(mut self, disabled: bool) -> Self {
        self.disabled = disabled;
        self
    }

    pub fn disabled_key(mut self, key: impl Into<String>) -> Self {
        self.disabled_key = Some(key.into());
        self
    }

    pub fn action(mut self, action: UiActionSpec) -> Self {
        self.action = Some(action);
        self
    }

    pub fn build(self) -> UiNode {
        UiNode::Button {
            id: self.id,
            label: self.label,
            icon: self.icon,
            primary: self.primary,
            destructive: self.destructive,
            disabled: self.disabled,
            disabled_key: self.disabled_key,
            action: self.action,
        }
    }
}

#[derive(Debug, Clone)]
pub struct UiInputBuilder {
    id: String,
    label: Option<String>,
    placeholder: Option<String>,
    value: String,
    bind: Option<String>,
    obscure: bool,
}

impl UiInputBuilder {
    pub fn label(mut self, label: impl Into<String>) -> Self {
        self.label = Some(label.into());
        self
    }

    pub fn placeholder(mut self, placeholder: impl Into<String>) -> Self {
        self.placeholder = Some(placeholder.into());
        self
    }

    pub fn value(mut self, value: impl Into<String>) -> Self {
        self.value = value.into();
        self
    }

    pub fn bind(mut self, bind: impl Into<String>) -> Self {
        self.bind = Some(bind.into());
        self
    }

    pub fn obscure(mut self, obscure: bool) -> Self {
        self.obscure = obscure;
        self
    }

    pub fn build(self) -> UiNode {
        UiNode::Input {
            id: self.id,
            label: self.label,
            placeholder: self.placeholder,
            value: self.value,
            bind: self.bind,
            obscure: self.obscure,
        }
    }
}

#[derive(Debug, Clone)]
pub struct UiSwitchBuilder {
    id: String,
    label: String,
    subtitle: Option<String>,
    value: bool,
    bind: Option<String>,
    action: Option<UiActionSpec>,
}

impl UiSwitchBuilder {
    pub fn subtitle(mut self, subtitle: impl Into<String>) -> Self {
        self.subtitle = Some(subtitle.into());
        self
    }

    pub fn value(mut self, value: bool) -> Self {
        self.value = value;
        self
    }

    pub fn bind(mut self, bind: impl Into<String>) -> Self {
        self.bind = Some(bind.into());
        self
    }

    pub fn action(mut self, action: UiActionSpec) -> Self {
        self.action = Some(action);
        self
    }

    pub fn build(self) -> UiNode {
        UiNode::Switch {
            id: self.id,
            label: self.label,
            subtitle: self.subtitle,
            value: self.value,
            bind: self.bind,
            action: self.action,
        }
    }
}

#[derive(Debug, Clone)]
pub struct UiTabsBuilder {
    id: String,
    selected: String,
    bind: Option<String>,
    options: Vec<UiOption>,
    action: Option<UiActionSpec>,
}

impl UiTabsBuilder {
    pub fn selected(mut self, selected: impl Into<String>) -> Self {
        self.selected = selected.into();
        self
    }

    pub fn bind(mut self, bind: impl Into<String>) -> Self {
        self.bind = Some(bind.into());
        self
    }

    pub fn action(mut self, action: UiActionSpec) -> Self {
        self.action = Some(action);
        self
    }

    pub fn build(self) -> UiNode {
        UiNode::Tabs {
            id: self.id,
            selected: self.selected,
            bind: self.bind,
            options: self.options,
            action: self.action,
        }
    }
}

#[derive(Debug, Clone)]
pub struct UiSelectBuilder {
    id: String,
    label: Option<String>,
    value: String,
    bind: Option<String>,
    options: Vec<UiOption>,
    action: Option<UiActionSpec>,
}

impl UiSelectBuilder {
    pub fn label(mut self, label: impl Into<String>) -> Self {
        self.label = Some(label.into());
        self
    }

    pub fn value(mut self, value: impl Into<String>) -> Self {
        self.value = value.into();
        self
    }

    pub fn bind(mut self, bind: impl Into<String>) -> Self {
        self.bind = Some(bind.into());
        self
    }

    pub fn action(mut self, action: UiActionSpec) -> Self {
        self.action = Some(action);
        self
    }

    pub fn build(self) -> UiNode {
        UiNode::Select {
            id: self.id,
            label: self.label,
            value: self.value,
            bind: self.bind,
            options: self.options,
            action: self.action,
        }
    }
}

#[derive(Debug, Clone)]
pub struct UiChipGroupBuilder {
    id: String,
    selected: Vec<String>,
    bind: Option<String>,
    multi: bool,
    options: Vec<UiOption>,
    action: Option<UiActionSpec>,
}

impl UiChipGroupBuilder {
    pub fn selected<I, S>(mut self, selected: I) -> Self
    where
        I: IntoIterator<Item = S>,
        S: Into<String>,
    {
        self.selected = selected.into_iter().map(Into::into).collect();
        self
    }

    pub fn bind(mut self, bind: impl Into<String>) -> Self {
        self.bind = Some(bind.into());
        self
    }

    pub fn multi(mut self, multi: bool) -> Self {
        self.multi = multi;
        self
    }

    pub fn action(mut self, action: UiActionSpec) -> Self {
        self.action = Some(action);
        self
    }

    pub fn build(self) -> UiNode {
        UiNode::ChipGroup {
            id: self.id,
            selected: self.selected,
            bind: self.bind,
            multi: self.multi,
            options: self.options,
            action: self.action,
        }
    }
}

#[derive(Debug, Clone)]
pub struct UiSortBuilder {
    id: String,
    bind: Option<String>,
    desc_bind: Option<String>,
    value: Option<String>,
    descending: bool,
    options: Vec<UiSortOption>,
    action: Option<UiActionSpec>,
}

impl UiSortBuilder {
    pub fn bind(mut self, bind: impl Into<String>) -> Self {
        self.bind = Some(bind.into());
        self
    }

    pub fn desc_bind(mut self, desc_bind: impl Into<String>) -> Self {
        self.desc_bind = Some(desc_bind.into());
        self
    }

    pub fn value(mut self, value: impl Into<String>) -> Self {
        self.value = Some(value.into());
        self
    }

    pub fn descending(mut self, descending: bool) -> Self {
        self.descending = descending;
        self
    }

    pub fn action(mut self, action: UiActionSpec) -> Self {
        self.action = Some(action);
        self
    }

    pub fn build(self) -> UiNode {
        UiNode::Sort {
            id: self.id,
            bind: self.bind,
            desc_bind: self.desc_bind,
            value: self.value,
            descending: self.descending,
            options: self.options,
            action: self.action,
        }
    }
}

#[derive(Debug, Clone)]
pub struct UiDataTableBuilder {
    id: String,
    items_key: String,
    item_key: String,
    columns: Vec<UiDataColumn>,
    sort_key_bind: Option<String>,
    sort_desc_bind: Option<String>,
    row_action: Option<UiActionSpec>,
    empty_text: Option<String>,
    dense: bool,
}

impl UiDataTableBuilder {
    pub fn sort_key_bind(mut self, bind: impl Into<String>) -> Self {
        self.sort_key_bind = Some(bind.into());
        self
    }

    pub fn sort_desc_bind(mut self, bind: impl Into<String>) -> Self {
        self.sort_desc_bind = Some(bind.into());
        self
    }

    pub fn row_action(mut self, action: UiActionSpec) -> Self {
        self.row_action = Some(action);
        self
    }

    pub fn empty_text(mut self, text: impl Into<String>) -> Self {
        self.empty_text = Some(text.into());
        self
    }

    pub fn dense(mut self, dense: bool) -> Self {
        self.dense = dense;
        self
    }

    pub fn build(self) -> UiNode {
        UiNode::DataTable {
            id: self.id,
            items_key: self.items_key,
            item_key: self.item_key,
            columns: self.columns,
            sort_key_bind: self.sort_key_bind,
            sort_desc_bind: self.sort_desc_bind,
            row_action: self.row_action,
            empty_text: self.empty_text,
            dense: self.dense,
        }
    }
}

#[derive(Debug, Clone)]
pub struct UiCondBuilder {
    key: String,
    equals: Option<Value>,
    truthy: Option<bool>,
    then: Vec<UiNode>,
    otherwise: Vec<UiNode>,
}

impl UiCondBuilder {
    pub fn equals(mut self, value: impl Into<Value>) -> Self {
        self.equals = Some(value.into());
        self
    }

    pub fn truthy(mut self, truthy: bool) -> Self {
        self.truthy = Some(truthy);
        self
    }

    pub fn then(mut self, nodes: Vec<UiNode>) -> Self {
        self.then = nodes;
        self
    }

    pub fn otherwise(mut self, nodes: Vec<UiNode>) -> Self {
        self.otherwise = nodes;
        self
    }

    pub fn build(self) -> UiNode {
        UiNode::Cond {
            key: self.key,
            equals: self.equals,
            truthy: self.truthy,
            then: self.then,
            otherwise: self.otherwise,
        }
    }
}

#[derive(Debug, Clone)]
pub struct UiBannerBuilder {
    icon: Option<String>,
    label: String,
    title: String,
    title_key: Option<String>,
    trailing: Option<String>,
    trailing_key: Option<String>,
    monospace: bool,
    tone: Option<UiTone>,
    action: Option<UiActionSpec>,
}

impl UiBannerBuilder {
    pub fn icon(mut self, icon: impl Into<String>) -> Self {
        self.icon = Some(icon.into());
        self
    }

    pub fn title(mut self, title: impl Into<String>) -> Self {
        self.title = title.into();
        self
    }

    pub fn title_key(mut self, key: impl Into<String>) -> Self {
        self.title_key = Some(key.into());
        self
    }

    pub fn trailing(mut self, trailing: impl Into<String>) -> Self {
        self.trailing = Some(trailing.into());
        self
    }

    pub fn trailing_key(mut self, key: impl Into<String>) -> Self {
        self.trailing_key = Some(key.into());
        self
    }

    pub fn monospace(mut self, monospace: bool) -> Self {
        self.monospace = monospace;
        self
    }

    pub fn tone(mut self, tone: UiTone) -> Self {
        self.tone = Some(tone);
        self
    }

    pub fn tone_opt(mut self, tone: Option<UiTone>) -> Self {
        self.tone = tone;
        self
    }

    pub fn action(mut self, action: UiActionSpec) -> Self {
        self.action = Some(action);
        self
    }

    pub fn build(self) -> UiNode {
        UiNode::Banner {
            icon: self.icon,
            label: self.label,
            title: self.title,
            title_key: self.title_key,
            trailing: self.trailing,
            trailing_key: self.trailing_key,
            monospace: self.monospace,
            tone: self.tone,
            action: self.action,
        }
    }
}

#[derive(Debug, Clone)]
pub struct UiExpandBuilder {
    title: String,
    subtitle: Option<String>,
    subtitle_key: Option<String>,
    icon: Option<String>,
    children: Vec<UiNode>,
}

impl UiExpandBuilder {
    pub fn subtitle(mut self, subtitle: impl Into<String>) -> Self {
        self.subtitle = Some(subtitle.into());
        self
    }

    pub fn subtitle_key(mut self, key: impl Into<String>) -> Self {
        self.subtitle_key = Some(key.into());
        self
    }

    pub fn icon(mut self, icon: impl Into<String>) -> Self {
        self.icon = Some(icon.into());
        self
    }

    pub fn build(self) -> UiNode {
        UiNode::Expand {
            title: self.title,
            subtitle: self.subtitle,
            subtitle_key: self.subtitle_key,
            icon: self.icon,
            children: self.children,
        }
    }
}

#[derive(Debug, Clone)]
pub struct UiItemListBuilder {
    id: String,
    items_key: String,
    item_key: String,
    title_field: String,
    subtitle_field: Option<String>,
    subtitle_prefix: Option<String>,
    subtitle_monospace: bool,
    badge_field: Option<String>,
    tag_field: Option<String>,
    meta_field: Option<String>,
    enabled_field: Option<String>,
    toggle_action: Option<UiActionSpec>,
    row_action: Option<UiActionSpec>,
    menu_actions: Vec<UiItemMenuAction>,
    empty_text: Option<String>,
    empty_icon: Option<String>,
}

impl UiItemListBuilder {
    pub fn subtitle_field(mut self, field: impl Into<String>) -> Self {
        self.subtitle_field = Some(field.into());
        self
    }

    pub fn subtitle_prefix(mut self, prefix: impl Into<String>) -> Self {
        self.subtitle_prefix = Some(prefix.into());
        self
    }

    pub fn subtitle_monospace(mut self, monospace: bool) -> Self {
        self.subtitle_monospace = monospace;
        self
    }

    pub fn badge_field(mut self, field: impl Into<String>) -> Self {
        self.badge_field = Some(field.into());
        self
    }

    pub fn tag_field(mut self, field: impl Into<String>) -> Self {
        self.tag_field = Some(field.into());
        self
    }

    pub fn meta_field(mut self, field: impl Into<String>) -> Self {
        self.meta_field = Some(field.into());
        self
    }

    pub fn enabled_field(mut self, field: impl Into<String>) -> Self {
        self.enabled_field = Some(field.into());
        self
    }

    pub fn toggle_action(mut self, action: UiActionSpec) -> Self {
        self.toggle_action = Some(action);
        self
    }

    pub fn row_action(mut self, action: UiActionSpec) -> Self {
        self.row_action = Some(action);
        self
    }

    pub fn menu_actions(mut self, actions: Vec<UiItemMenuAction>) -> Self {
        self.menu_actions = actions;
        self
    }

    pub fn menu_action(mut self, action: UiItemMenuAction) -> Self {
        self.menu_actions.push(action);
        self
    }

    pub fn empty_text(mut self, text: impl Into<String>) -> Self {
        self.empty_text = Some(text.into());
        self
    }

    pub fn empty_icon(mut self, icon: impl Into<String>) -> Self {
        self.empty_icon = Some(icon.into());
        self
    }

    pub fn build(self) -> UiNode {
        UiNode::ItemList {
            id: self.id,
            items_key: self.items_key,
            item_key: self.item_key,
            title_field: self.title_field,
            subtitle_field: self.subtitle_field,
            subtitle_prefix: self.subtitle_prefix,
            subtitle_monospace: self.subtitle_monospace,
            badge_field: self.badge_field,
            tag_field: self.tag_field,
            meta_field: self.meta_field,
            enabled_field: self.enabled_field,
            toggle_action: self.toggle_action,
            row_action: self.row_action,
            menu_actions: self.menu_actions,
            empty_text: self.empty_text,
            empty_icon: self.empty_icon,
        }
    }
}

#[derive(Debug, Clone)]
pub struct UiSparklineBuilder {
    metric_key: Option<String>,
    labels: Vec<(String, String)>,
    window_secs: Option<u32>,
    values: Vec<f64>,
    values_key: Option<String>,
    tone: Option<UiTone>,
    height: Option<f32>,
    label: Option<String>,
}

impl UiSparklineBuilder {
    pub fn metric_key(mut self, key: impl Into<String>) -> Self {
        self.metric_key = Some(key.into());
        self
    }

    pub fn label_pair(mut self, key: impl Into<String>, value: impl Into<String>) -> Self {
        self.labels.push((key.into(), value.into()));
        self
    }

    pub fn labels(mut self, labels: Vec<(String, String)>) -> Self {
        self.labels = labels;
        self
    }

    pub fn window_secs(mut self, secs: u32) -> Self {
        self.window_secs = Some(secs);
        self
    }

    pub fn values(mut self, values: Vec<f64>) -> Self {
        self.values = values;
        self
    }

    pub fn values_key(mut self, key: impl Into<String>) -> Self {
        self.values_key = Some(key.into());
        self
    }

    pub fn tone(mut self, tone: UiTone) -> Self {
        self.tone = Some(tone);
        self
    }

    pub fn tone_opt(mut self, tone: Option<UiTone>) -> Self {
        self.tone = tone;
        self
    }

    pub fn height(mut self, height: f32) -> Self {
        self.height = Some(height);
        self
    }

    pub fn label(mut self, label: impl Into<String>) -> Self {
        self.label = Some(label.into());
        self
    }

    pub fn build(self) -> UiNode {
        UiNode::Sparkline {
            metric_key: self.metric_key,
            labels: self.labels,
            window_secs: self.window_secs,
            values: self.values,
            values_key: self.values_key,
            tone: self.tone,
            height: self.height,
            label: self.label,
        }
    }
}

#[derive(Debug, Clone)]
pub struct UiTimeSeriesChartBuilder {
    title: Option<String>,
    series: Vec<UiChartSeries>,
    window_secs: Option<u32>,
    unit: Option<String>,
    y_max: Option<f64>,
    height: Option<f32>,
    area_fill: bool,
}

impl UiTimeSeriesChartBuilder {
    pub fn title(mut self, title: impl Into<String>) -> Self {
        self.title = Some(title.into());
        self
    }

    pub fn window_secs(mut self, secs: u32) -> Self {
        self.window_secs = Some(secs);
        self
    }

    pub fn unit(mut self, unit: impl Into<String>) -> Self {
        self.unit = Some(unit.into());
        self
    }

    pub fn y_max(mut self, y_max: f64) -> Self {
        self.y_max = Some(y_max);
        self
    }

    pub fn height(mut self, height: f32) -> Self {
        self.height = Some(height);
        self
    }

    pub fn area_fill(mut self, area_fill: bool) -> Self {
        self.area_fill = area_fill;
        self
    }

    pub fn build(self) -> UiNode {
        UiNode::TimeSeriesChart {
            title: self.title,
            series: self.series,
            window_secs: self.window_secs,
            unit: self.unit,
            y_max: self.y_max,
            height: self.height,
            area_fill: self.area_fill,
        }
    }
}

#[derive(Debug, Clone)]
pub struct UiHeatGridBuilder {
    title: Option<String>,
    cells: Vec<UiHeatCell>,
    cells_key: Option<String>,
    metric_prefix: Option<String>,
    max_value: Option<f64>,
    columns: Option<u8>,
}

impl UiHeatGridBuilder {
    pub fn title(mut self, title: impl Into<String>) -> Self {
        self.title = Some(title.into());
        self
    }

    pub fn cells(mut self, cells: Vec<UiHeatCell>) -> Self {
        self.cells = cells;
        self
    }

    pub fn cells_key(mut self, key: impl Into<String>) -> Self {
        self.cells_key = Some(key.into());
        self
    }

    pub fn metric_prefix(mut self, prefix: impl Into<String>) -> Self {
        self.metric_prefix = Some(prefix.into());
        self
    }

    pub fn max_value(mut self, max_value: f64) -> Self {
        self.max_value = Some(max_value);
        self
    }

    pub fn columns(mut self, columns: u8) -> Self {
        self.columns = Some(columns);
        self
    }

    pub fn build(self) -> UiNode {
        UiNode::HeatGrid {
            title: self.title,
            cells: self.cells,
            cells_key: self.cells_key,
            metric_prefix: self.metric_prefix,
            max_value: self.max_value,
            columns: self.columns,
        }
    }
}

#[derive(Debug, Clone)]
pub struct UiImageBuilder {
    src: Option<String>,
    src_key: Option<String>,
    alt: Option<String>,
    width: Option<f32>,
    height: Option<f32>,
    fit: Option<UiImageFit>,
    radius: Option<f32>,
}

impl UiImageBuilder {
    pub fn src(mut self, src: impl Into<String>) -> Self {
        self.src = Some(src.into());
        self
    }

    pub fn src_key(mut self, key: impl Into<String>) -> Self {
        self.src_key = Some(key.into());
        self
    }

    pub fn alt(mut self, alt: impl Into<String>) -> Self {
        self.alt = Some(alt.into());
        self
    }

    pub fn width(mut self, width: f32) -> Self {
        self.width = Some(width);
        self
    }

    pub fn height(mut self, height: f32) -> Self {
        self.height = Some(height);
        self
    }

    pub fn fit(mut self, fit: UiImageFit) -> Self {
        self.fit = Some(fit);
        self
    }

    pub fn radius(mut self, radius: f32) -> Self {
        self.radius = Some(radius);
        self
    }

    pub fn build(self) -> UiNode {
        UiNode::Image {
            src: self.src,
            src_key: self.src_key,
            alt: self.alt,
            width: self.width,
            height: self.height,
            fit: self.fit,
            radius: self.radius,
        }
    }
}

#[derive(Debug, Clone)]
pub struct UiEmptyBuilder {
    title: String,
    subtitle: Option<String>,
    subtitle_key: Option<String>,
    icon: Option<String>,
    action_label: Option<String>,
    action: Option<UiActionSpec>,
}

impl UiEmptyBuilder {
    pub fn subtitle(mut self, subtitle: impl Into<String>) -> Self {
        self.subtitle = Some(subtitle.into());
        self
    }

    pub fn subtitle_key(mut self, key: impl Into<String>) -> Self {
        self.subtitle_key = Some(key.into());
        self
    }

    pub fn icon(mut self, icon: impl Into<String>) -> Self {
        self.icon = Some(icon.into());
        self
    }

    pub fn action(mut self, label: impl Into<String>, action: UiActionSpec) -> Self {
        self.action_label = Some(label.into());
        self.action = Some(action);
        self
    }

    pub fn action_label(mut self, label: impl Into<String>) -> Self {
        self.action_label = Some(label.into());
        self
    }

    pub fn action_spec(mut self, action: UiActionSpec) -> Self {
        self.action = Some(action);
        self
    }

    pub fn build(self) -> UiNode {
        UiNode::Empty {
            title: self.title,
            subtitle: self.subtitle,
            subtitle_key: self.subtitle_key,
            icon: self.icon,
            action_label: self.action_label,
            action: self.action,
        }
    }
}

#[derive(Debug, Clone)]
pub struct UiKvRowBuilder {
    label: String,
    value: String,
    value_key: Option<String>,
    monospace: bool,
}

impl UiKvRowBuilder {
    pub fn value(mut self, value: impl Into<String>) -> Self {
        self.value = value.into();
        self
    }

    pub fn value_key(mut self, key: impl Into<String>) -> Self {
        self.value_key = Some(key.into());
        self
    }

    pub fn monospace(mut self, monospace: bool) -> Self {
        self.monospace = monospace;
        self
    }

    pub fn build(self) -> UiNode {
        UiNode::KvRow {
            label: self.label,
            value: self.value,
            value_key: self.value_key,
            monospace: self.monospace,
        }
    }
}

#[derive(Debug, Clone)]
pub struct UiLogViewBuilder {
    lines: Vec<String>,
    lines_key: Option<String>,
}

impl UiLogViewBuilder {
    pub fn lines(mut self, lines: Vec<String>) -> Self {
        self.lines = lines;
        self
    }

    pub fn lines_key(mut self, key: impl Into<String>) -> Self {
        self.lines_key = Some(key.into());
        self
    }

    pub fn build(self) -> UiNode {
        UiNode::LogView { lines: self.lines, lines_key: self.lines_key }
    }
}

#[derive(Debug, Clone)]
pub struct UiSearchBarBuilder {
    id: String,
    bind: String,
    placeholder: Option<String>,
}

impl UiSearchBarBuilder {
    pub fn placeholder(mut self, placeholder: impl Into<String>) -> Self {
        self.placeholder = Some(placeholder.into());
        self
    }

    pub fn build(self) -> UiNode {
        UiNode::SearchBar { id: self.id, bind: self.bind, placeholder: self.placeholder }
    }
}

impl_into_ui_node!(
    UiColumnBuilder,
    UiRowBuilder,
    UiGridBuilder,
    UiCardBuilder,
    UiListTileBuilder,
    UiKvRowBuilder,
    UiStatBuilder,
    UiBadgeBuilder,
    UiTextBuilder,
    UiLogViewBuilder,
    UiProgressBuilder,
    UiButtonBuilder,
    UiInputBuilder,
    UiSwitchBuilder,
    UiTabsBuilder,
    UiSelectBuilder,
    UiChipGroupBuilder,
    UiSearchBarBuilder,
    UiSortBuilder,
    UiDataTableBuilder,
    UiCondBuilder,
    UiBannerBuilder,
    UiExpandBuilder,
    UiItemListBuilder,
    UiSparklineBuilder,
    UiTimeSeriesChartBuilder,
    UiHeatGridBuilder,
    UiImageBuilder,
    UiEmptyBuilder,
);

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn builder_defaults_and_into_ui_node_work() {
        let chart: UiNode = UiNode::time_series_chart_builder(vec![UiChartSeries::inline(
            "CPU",
            vec![10.0, 20.0],
        )])
        .into();
        assert!(matches!(
            chart,
            UiNode::TimeSeriesChart { area_fill: true, window_secs: None, .. }
        ));

        let spark_short = UiNode::sparkline("core.cpu.total");
        assert!(matches!(
            spark_short,
            UiNode::Sparkline { window_secs: Some(300), .. }
        ));

        let spark_builder: UiNode = UiNode::sparkline_builder().values(vec![1.0, 2.0]).into();
        assert!(matches!(
            spark_builder,
            UiNode::Sparkline { window_secs: None, metric_key: None, .. }
        ));

        let kv: UiNode = UiNode::kv_builder("Host")
            .value("-")
            .value_key("hostName")
            .monospace(true)
            .into();
        assert!(matches!(
            kv,
            UiNode::KvRow {
                ref label,
                ref value,
                value_key: Some(ref k),
                monospace: true,
                ..
            } if label == "Host" && value == "-" && k == "hostName"
        ));

        let log: UiNode = UiNode::log_view_builder()
            .lines(vec!["init".into()])
            .lines_key("logs")
            .into();
        assert!(matches!(
            log,
            UiNode::LogView { ref lines, lines_key: Some(ref k), .. }
                if lines == &vec!["init".to_string()] && k == "logs"
        ));

        let search: UiNode = UiNode::search_bar_builder("q", "query").into();
        assert!(matches!(
            search,
            UiNode::SearchBar { ref id, ref bind, placeholder: None, .. }
                if id == "q" && bind == "query"
        ));
    }
}
